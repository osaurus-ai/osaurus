//
//  ServerConfiguration.swift
//  osaurus
//
//  Created by Terence on 8/17/25.
//

import Foundation

/// Appearance mode setting for the app
public enum AppearanceMode: String, Codable, CaseIterable, Sendable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    public var displayName: String {
        switch self {
        case .system: return L("System")
        case .light: return L("Light")
        case .dark: return L("Dark")
        }
    }
}

/// Configuration settings for the server
public struct ServerConfiguration: Codable, Equatable, Sendable {
    /// Metal's default working-set ceiling on unified memory is ~75% of
    /// physical RAM, so a projection under 0.80 is a load that routinely
    /// succeeds without pressure — warning below that flagged everyday
    /// fits and users learned to ignore the banner.
    public static let defaultModelLoadRAMSoftThreshold = 0.80
    public static let defaultModelLoadRAMHardThreshold = 0.90

    /// Server port (1-65535)
    public var port: Int

    /// Expose the server to the local network (0.0.0.0) or keep it on localhost (127.0.0.1)
    public var exposeToNetwork: Bool

    /// BSD name of the adapter whose address Osaurus shows and shares
    /// (`en0`, `utun4`). Nil is Automatic: the first Wi-Fi or Ethernet adapter.
    public var networkInterface: String?

    /// While exposed, listen only on `networkInterface` (plus 127.0.0.1)
    /// instead of every adapter. Ignored when `networkInterface` is nil.
    public var bindToNetworkInterface: Bool

    /// Start the server when Osaurus opens. Off keeps it stopped until the
    /// user, `osaurus serve`, or (with `startServerWhenAsked`) a request
    /// turns it on.
    public var startServerOnLaunch: Bool

    /// Let Shortcuts and the `osaurus` command turn on a stopped server.
    public var startServerWhenAsked: Bool

    /// Start Osaurus automatically at login
    public var startAtLogin: Bool

    /// Hide the dock icon (run as accessory app)
    public var hideDockIcon: Bool

    /// Appearance mode (system, light, or dark)
    public var appearanceMode: AppearanceMode

    /// The active custom theme; nil is the built-in Osaurus theme.
    public var activeThemeId: UUID?

    /// Global UI font scale applied on top of the active theme's font sizes.
    /// 1.0 is the theme's own sizing; clamped to `fontSizeMultiplierRange`.
    public var fontSizeMultiplier: Double

    /// Number of threads for the event loop group
    public let numberOfThreads: Int

    /// Server backlog size
    public let backlog: Int32

    // MARK: - Generation Settings (UI adjustable)
    /// Default top-p sampling for generation (can be overridden per request)
    public var genTopP: Float

    // KV cache quantization (kvBits, kvGroupSize, quantizedKVStart, turboQuant)
    // and prefill step sizing are owned by the vmlx-swift package.

    /// List of allowed origins for CORS. Empty disables CORS. Use "*" to allow any origin.
    public var allowedOrigins: [String]

    /// Optional validated proxy endpoint used by outbound URLSession traffic.
    public var globalProxyURL: String?

    /// Memory management policy for loaded models
    public var modelEvictionPolicy: ModelEvictionPolicy

    /// Idle memory residency policy for loaded local models.
    public var modelIdleResidencyPolicy: ModelIdleResidencyPolicy

    /// Under `.automatic`, how long a chat model may sit without a request
    /// before it unloads, counting time the Mac was asleep. `nil` is Off.
    public var modelAutomaticIdleLimitSeconds: Int?

    /// Load the selected local chat model when the user starts typing.
    public var loadModelWhileTyping: Bool

    /// Projected physical-memory fraction above which a model load is marked tight.
    public var modelLoadRAMSoftThreshold: Double

    /// Projected physical-memory fraction above which a model load is marked
    /// very tight. This is advisory telemetry, not a load/download block.
    public var modelLoadRAMHardThreshold: Double

    /// Maximum HTTP request body size, in bytes, accepted by the public
    /// server before it returns `413 Payload Too Large`. Caps memory
    /// pressure from unauthenticated clients sending oversized bodies.
    /// Default: 32 MiB (generous for multimodal chat completions).
    public var maxRequestBodyBytes: Int

    /// Tighter ceiling for the pairing routes (`/pair-invite`,
    /// `/secure/session`), which are unauthenticated and
    /// only ever carry a small JSON envelope. A 64 KiB cap is several
    /// orders of magnitude more than a real pairing request needs.
    public var maxPairingBodyBytes: Int

    private enum CodingKeys: String, CodingKey {
        case port
        case exposeToNetwork
        case networkInterface
        case bindToNetworkInterface
        case startServerOnLaunch
        case startServerWhenAsked
        case startAtLogin
        case hideDockIcon
        case appearanceMode
        case activeThemeId
        case fontSizeMultiplier
        case numberOfThreads
        case backlog
        case genTopP
        case allowedOrigins
        case globalProxyURL
        case modelEvictionPolicy
        case modelIdleResidencyPolicy
        case modelAutomaticIdleLimitSeconds
        case loadModelWhileTyping
        case modelLoadRAMSoftThreshold
        case modelLoadRAMHardThreshold
        case maxRequestBodyBytes
        case maxPairingBodyBytes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ServerConfiguration.default
        self.port = try container.decodeIfPresent(Int.self, forKey: .port) ?? defaults.port
        self.exposeToNetwork =
            try container.decodeIfPresent(Bool.self, forKey: .exposeToNetwork) ?? defaults.exposeToNetwork
        self.networkInterface = Self.normalizedNetworkInterface(
            try? container.decodeIfPresent(String.self, forKey: .networkInterface)
        )
        self.bindToNetworkInterface =
            (try? container.decodeIfPresent(Bool.self, forKey: .bindToNetworkInterface))
            ?? defaults.bindToNetworkInterface
        self.startServerOnLaunch =
            (try? container.decodeIfPresent(Bool.self, forKey: .startServerOnLaunch))
            ?? defaults.startServerOnLaunch
        self.startServerWhenAsked =
            (try? container.decodeIfPresent(Bool.self, forKey: .startServerWhenAsked))
            ?? defaults.startServerWhenAsked
        self.startAtLogin =
            try container.decodeIfPresent(Bool.self, forKey: .startAtLogin) ?? defaults.startAtLogin
        self.hideDockIcon =
            try container.decodeIfPresent(Bool.self, forKey: .hideDockIcon) ?? defaults.hideDockIcon
        self.appearanceMode =
            try container.decodeIfPresent(AppearanceMode.self, forKey: .appearanceMode) ?? defaults.appearanceMode
        self.activeThemeId = try? container.decodeIfPresent(UUID.self, forKey: .activeThemeId)
        self.fontSizeMultiplier = Self.clampedFontSizeMultiplier(
            try container.decodeIfPresent(Double.self, forKey: .fontSizeMultiplier)
                ?? defaults.fontSizeMultiplier
        )
        self.numberOfThreads =
            try container.decodeIfPresent(Int.self, forKey: .numberOfThreads) ?? defaults.numberOfThreads
        self.backlog = try container.decodeIfPresent(Int32.self, forKey: .backlog) ?? defaults.backlog
        self.genTopP = try container.decodeIfPresent(Float.self, forKey: .genTopP) ?? defaults.genTopP
        self.allowedOrigins =
            try container.decodeIfPresent([String].self, forKey: .allowedOrigins)
            ?? defaults.allowedOrigins
        self.globalProxyURL = try container.decodeIfPresent(String.self, forKey: .globalProxyURL)
        self.modelEvictionPolicy =
            try container.decodeIfPresent(ModelEvictionPolicy.self, forKey: .modelEvictionPolicy)
            ?? defaults.modelEvictionPolicy
        self.modelIdleResidencyPolicy =
            (try? container.decodeIfPresent(ModelIdleResidencyPolicy.self, forKey: .modelIdleResidencyPolicy))
            ?? defaults.modelIdleResidencyPolicy
        // A present `null` is an explicit Off; a missing or malformed value takes the default.
        if (try? container.decodeNil(forKey: .modelAutomaticIdleLimitSeconds)) == true {
            self.modelAutomaticIdleLimitSeconds = nil
        } else if let seconds = try? container.decodeIfPresent(Int.self, forKey: .modelAutomaticIdleLimitSeconds) {
            self.modelAutomaticIdleLimitSeconds = Self.clampedAutomaticIdleLimit(seconds)
        } else {
            self.modelAutomaticIdleLimitSeconds = defaults.modelAutomaticIdleLimitSeconds
        }
        self.loadModelWhileTyping =
            (try? container.decodeIfPresent(Bool.self, forKey: .loadModelWhileTyping))
            ?? defaults.loadModelWhileTyping
        var decodedSoft =
            try container.decodeIfPresent(Double.self, forKey: .modelLoadRAMSoftThreshold)
            ?? defaults.modelLoadRAMSoftThreshold
        // The soft default was 0.70 before it was raised to 0.80, and saves
        // persist the resolved value, so upgraded installs would keep the old
        // warn point forever. A persisted value exactly equal to the old
        // default is the untouched default, not a user choice — repair it.
        if decodedSoft == 0.70 {
            decodedSoft = defaults.modelLoadRAMSoftThreshold
        }
        let decodedHard =
            try container.decodeIfPresent(Double.self, forKey: .modelLoadRAMHardThreshold)
            ?? defaults.modelLoadRAMHardThreshold
        let normalized = Self.normalizedModelLoadRAMThresholds(
            soft: decodedSoft,
            hard: decodedHard
        )
        self.modelLoadRAMSoftThreshold = normalized.soft
        self.modelLoadRAMHardThreshold = normalized.hard
        self.maxRequestBodyBytes =
            try container.decodeIfPresent(Int.self, forKey: .maxRequestBodyBytes)
            ?? defaults.maxRequestBodyBytes
        self.maxPairingBodyBytes =
            try container.decodeIfPresent(Int.self, forKey: .maxPairingBodyBytes)
            ?? defaults.maxPairingBodyBytes
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(port, forKey: .port)
        try container.encode(exposeToNetwork, forKey: .exposeToNetwork)
        try container.encodeIfPresent(networkInterface, forKey: .networkInterface)
        try container.encode(bindToNetworkInterface, forKey: .bindToNetworkInterface)
        try container.encode(startServerOnLaunch, forKey: .startServerOnLaunch)
        try container.encode(startServerWhenAsked, forKey: .startServerWhenAsked)
        try container.encode(startAtLogin, forKey: .startAtLogin)
        try container.encode(hideDockIcon, forKey: .hideDockIcon)
        try container.encode(appearanceMode, forKey: .appearanceMode)
        try container.encodeIfPresent(activeThemeId, forKey: .activeThemeId)
        try container.encode(fontSizeMultiplier, forKey: .fontSizeMultiplier)
        try container.encode(numberOfThreads, forKey: .numberOfThreads)
        try container.encode(backlog, forKey: .backlog)
        try container.encode(genTopP, forKey: .genTopP)
        try container.encode(allowedOrigins, forKey: .allowedOrigins)
        try container.encodeIfPresent(globalProxyURL, forKey: .globalProxyURL)
        try container.encode(modelEvictionPolicy, forKey: .modelEvictionPolicy)
        try container.encode(modelIdleResidencyPolicy, forKey: .modelIdleResidencyPolicy)
        if let modelAutomaticIdleLimitSeconds {
            try container.encode(modelAutomaticIdleLimitSeconds, forKey: .modelAutomaticIdleLimitSeconds)
        } else {
            try container.encodeNil(forKey: .modelAutomaticIdleLimitSeconds)
        }
        try container.encode(loadModelWhileTyping, forKey: .loadModelWhileTyping)
        try container.encode(modelLoadRAMSoftThreshold, forKey: .modelLoadRAMSoftThreshold)
        try container.encode(modelLoadRAMHardThreshold, forKey: .modelLoadRAMHardThreshold)
        try container.encode(maxRequestBodyBytes, forKey: .maxRequestBodyBytes)
        try container.encode(maxPairingBodyBytes, forKey: .maxPairingBodyBytes)
    }

    public init(
        port: Int,
        exposeToNetwork: Bool,
        networkInterface: String? = nil,
        bindToNetworkInterface: Bool = false,
        startServerOnLaunch: Bool = true,
        startServerWhenAsked: Bool = true,
        startAtLogin: Bool,
        hideDockIcon: Bool = false,
        appearanceMode: AppearanceMode = .system,
        activeThemeId: UUID? = nil,
        fontSizeMultiplier: Double = 1.0,
        numberOfThreads: Int,
        backlog: Int32,
        genTopP: Float,
        allowedOrigins: [String] = [],
        globalProxyURL: String? = nil,
        modelEvictionPolicy: ModelEvictionPolicy = .strictSingleModel,
        modelIdleResidencyPolicy: ModelIdleResidencyPolicy = .standard,
        modelAutomaticIdleLimitSeconds: Int? = Self.defaultAutomaticIdleLimitSeconds,
        loadModelWhileTyping: Bool = true,
        modelLoadRAMSoftThreshold: Double = Self.defaultModelLoadRAMSoftThreshold,
        modelLoadRAMHardThreshold: Double = Self.defaultModelLoadRAMHardThreshold,
        maxRequestBodyBytes: Int = 32 * 1024 * 1024,
        maxPairingBodyBytes: Int = 64 * 1024
    ) {
        self.port = port
        self.exposeToNetwork = exposeToNetwork
        self.networkInterface = Self.normalizedNetworkInterface(networkInterface)
        self.bindToNetworkInterface = bindToNetworkInterface
        self.startServerOnLaunch = startServerOnLaunch
        self.startServerWhenAsked = startServerWhenAsked
        self.startAtLogin = startAtLogin
        self.hideDockIcon = hideDockIcon
        self.appearanceMode = appearanceMode
        self.activeThemeId = activeThemeId
        self.fontSizeMultiplier = Self.clampedFontSizeMultiplier(fontSizeMultiplier)
        self.numberOfThreads = numberOfThreads
        self.backlog = backlog
        self.genTopP = genTopP
        self.allowedOrigins = allowedOrigins
        self.globalProxyURL = globalProxyURL
        self.modelEvictionPolicy = modelEvictionPolicy
        self.modelIdleResidencyPolicy = modelIdleResidencyPolicy
        self.modelAutomaticIdleLimitSeconds = Self.clampedAutomaticIdleLimit(modelAutomaticIdleLimitSeconds)
        self.loadModelWhileTyping = loadModelWhileTyping
        let normalized = Self.normalizedModelLoadRAMThresholds(
            soft: modelLoadRAMSoftThreshold,
            hard: modelLoadRAMHardThreshold
        )
        self.modelLoadRAMSoftThreshold = normalized.soft
        self.modelLoadRAMHardThreshold = normalized.hard
        self.maxRequestBodyBytes = maxRequestBodyBytes
        self.maxPairingBodyBytes = maxPairingBodyBytes
    }

    /// Default configuration
    public static var `default`: ServerConfiguration {
        ServerConfiguration(
            port: 1337,
            exposeToNetwork: false,
            startAtLogin: false,
            hideDockIcon: false,
            appearanceMode: .system,
            numberOfThreads: ProcessInfo.processInfo.activeProcessorCount,
            backlog: 256,
            genTopP: 1.0,
            allowedOrigins: [],
            globalProxyURL: nil,
            modelEvictionPolicy: .strictSingleModel,
            modelIdleResidencyPolicy: .standard,
            modelAutomaticIdleLimitSeconds: Self.defaultAutomaticIdleLimitSeconds,
            loadModelWhileTyping: true,
            modelLoadRAMSoftThreshold: Self.defaultModelLoadRAMSoftThreshold,
            modelLoadRAMHardThreshold: Self.defaultModelLoadRAMHardThreshold,
            maxRequestBodyBytes: 32 * 1024 * 1024,
            maxPairingBodyBytes: 64 * 1024
        )
    }

    public static let defaultAutomaticIdleLimitSeconds: Int? = 3_600

    /// Idle Limit picker values. `nil` is Off.
    public static let automaticIdleLimitPresets: [Int?] = [1_800, 3_600, 14_400, nil]

    public static func automaticIdleLimitDisplayName(_ seconds: Int?) -> String {
        switch seconds {
        case nil: return L("Off")
        case 1_800: return L("30 minutes")
        case 3_600: return L("1 hour")
        case 14_400: return L("4 hours")
        case let seconds?:
            let minutes = max(1, seconds / 60)
            return minutes % 60 == 0
                ? String(format: L("%d hours"), minutes / 60)
                : String(format: L("%d minutes"), minutes)
        }
    }

    static func clampedAutomaticIdleLimit(_ seconds: Int?) -> Int? {
        seconds.map { min(max($0, 60), 86_400) }
    }

    public static func normalizedModelLoadRAMThresholds(
        soft: Double,
        hard: Double
    ) -> (soft: Double, hard: Double) {
        let safeSoft = soft.isFinite ? soft : Self.defaultModelLoadRAMSoftThreshold
        let safeHard = hard.isFinite ? hard : Self.defaultModelLoadRAMHardThreshold
        let clampedSoft = min(max(safeSoft, 0.0), 1.0)
        let clampedHard = min(max(safeHard, 0.0), 1.0)
        return (min(clampedSoft, clampedHard), max(clampedSoft, clampedHard))
    }

    /// Allowed range for `fontSizeMultiplier`.
    public static let fontSizeMultiplierRange: ClosedRange<Double> = 0.7 ... 1.6

    public static func clampedFontSizeMultiplier(_ value: Double) -> Double {
        guard value.isFinite else { return 1.0 }
        return min(max(value, fontSizeMultiplierRange.lowerBound), fontSizeMultiplierRange.upperBound)
    }

    static func normalizedNetworkInterface(_ name: String?) -> String? {
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// Whether the server should listen only on the chosen adapter.
    public var restrictsToNetworkInterface: Bool {
        exposeToNetwork && bindToNetworkInterface && networkInterface != nil
    }

    /// Validates if the port is in valid range
    public var isValidPort: Bool {
        (1 ..< 65536).contains(port)
    }
}

/// User policy for keeping local model weights resident after the last stream
/// releases its lease.
public enum ModelIdleResidencyPolicy: Codable, Equatable, Hashable, Sendable {
    /// Stay loaded while in use; release for a reason (window close, idle
    /// limit, finished run, critical memory pressure, eviction).
    case automatic
    case immediately
    case afterSeconds(Int)
    case never

    private enum Mode: String, Codable {
        case automatic
        case immediately
        case afterSeconds = "after_seconds"
        case never
    }

    private enum CodingKeys: String, CodingKey {
        case mode
        case seconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let mode = try container.decode(Mode.self, forKey: .mode)
        switch mode {
        case .automatic:
            self = .automatic
        case .immediately:
            self = .immediately
        case .afterSeconds:
            let decodedSeconds = try container.decode(Int.self, forKey: .seconds)
            self = .afterSeconds(Self.clampPersistedSeconds(decodedSeconds))
        case .never:
            self = .never
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .automatic:
            try container.encode(Mode.automatic, forKey: .mode)
        case .immediately:
            try container.encode(Mode.immediately, forKey: .mode)
        case .afterSeconds(let seconds):
            try container.encode(Mode.afterSeconds, forKey: .mode)
            try container.encode(Self.clampPersistedSeconds(seconds), forKey: .seconds)
        case .never:
            try container.encode(Mode.never, forKey: .mode)
        }
    }

    public static let standard: ModelIdleResidencyPolicy = .automatic

    /// Settings picker presets.
    public static let presets: [ModelIdleResidencyPolicy] = [
        .automatic,
        .afterSeconds(30),
        .afterSeconds(300),
        .afterSeconds(900),
        .afterSeconds(1_800),
        .afterSeconds(3_600),
        .immediately,
        .never,
    ]

    public var displayName: String {
        switch self {
        case .automatic:
            return L("Automatic")
        case .immediately:
            return L("Immediately")
        case .afterSeconds(30):
            return L("After 30 seconds")
        case .afterSeconds(300):
            return L("After 5 minutes")
        case .afterSeconds(900):
            return L("After 15 minutes")
        case .afterSeconds(1_800):
            return L("After 30 minutes")
        case .afterSeconds(3_600):
            return L("After 1 hour")
        case .afterSeconds(let seconds):
            let minutes = max(1, seconds / 60)
            return String(format: L("After %d minutes"), minutes)
        case .never:
            return L("Never")
        }
    }

    public var description: String {
        let reloadCost = L("The next message reloads the model first, which can take a while for large models.")
        switch self {
        case .automatic:
            return L(
                "Stays loaded while you use it. Unloads when its last chat window closes, after the idle limit, when another model needs the room, or when macOS reports critical memory pressure."
            ) + " "
                + L("Models loaded by the API, a plugin or an agent have no idle limit. Unload in the menu bar releases them.")
        case .immediately:
            return L("Unloads model memory when the last generation finishes.") + " " + reloadCost
        case .afterSeconds(30):
            return L(
                "Unloads after 30 seconds without a request, or when the last chat window using the model closes. Active requests finish first."
            ) + " " + reloadCost
        case .afterSeconds(let seconds):
            return String(
                format: L("Unloads after %d minutes without a request, or when the last chat window using the model closes. Active requests finish first."),
                max(1, seconds / 60)
            ) + " " + reloadCost
        case .never:
            return L(
                "Never unloads automatically, even when memory is low. Manual unload, switching models, settings that need a reload, and quitting still unload it."
            )
        }
    }

    public var seconds: Int? {
        switch self {
        case .automatic:
            return nil
        case .immediately:
            return 0
        case .afterSeconds(let seconds):
            return seconds
        case .never:
            return nil
        }
    }

    private static func clampPersistedSeconds(_ seconds: Int) -> Int {
        min(max(seconds, 30), 86_400)
    }
}

/// Policy for managing model eviction from memory
public enum ModelEvictionPolicy: String, Codable, CaseIterable, Sendable {
    /// Strictly keep only one model loaded at a time (safest for memory)
    case strictSingleModel = "Strict (One Model)"
    /// Allow multiple models (best for high RAM systems or rapid switching)
    case manualMultiModel = "Flexible (Multi Model)"

    public var displayName: String {
        switch self {
        case .strictSingleModel: return L("Strict (One Model)")
        case .manualMultiModel: return L("Flexible (Multi Model)")
        }
    }

    public var description: String {
        switch self {
        case .strictSingleModel:
            return L("Automatically unloads other models. Recommended for standard use.")
        case .manualMultiModel:
            return L("Allows multiple resident models. The idle-unload setting still applies.")
        }
    }
}
