//
//  AgentChannelTransportHealth.swift
//  osaurus
//
//  Shared health state for Agent Channel receive transports.
//

import Foundation

enum AgentChannelTransportHealthSeverity: String, Codable, CaseIterable, Sendable {
    case info
    case warning
    case error
}

enum AgentChannelTransportHealthStatus: String, Codable, CaseIterable, Sendable {
    case disabled
    case idle
    case healthy
    case degraded
    case conflict
    case failed
}

struct AgentChannelTransportHealthState: Codable, Equatable, Sendable {
    var connectionId: String
    var transportId: String
    var provider: AgentChannelKind
    var status: AgentChannelTransportHealthStatus
    var severity: AgentChannelTransportHealthSeverity
    var summary: String
    var detail: String?
    var isRunning: Bool
    var receiveEnabled: Bool
    var lastSuccessAt: Date?
    var lastFailureAt: Date?
    var nextRetryAt: Date?
    var consecutiveFailures: Int
    var lastReceivedCount: Int
    var lastStoredCount: Int
    var dispatchAttemptedCount: Int
    var dispatchSuppressedCount: Int
    var updatedAt: Date

    init(
        connectionId: String,
        transportId: String,
        provider: AgentChannelKind,
        status: AgentChannelTransportHealthStatus,
        severity: AgentChannelTransportHealthSeverity,
        summary: String,
        detail: String? = nil,
        isRunning: Bool,
        receiveEnabled: Bool,
        lastSuccessAt: Date? = nil,
        lastFailureAt: Date? = nil,
        nextRetryAt: Date? = nil,
        consecutiveFailures: Int = 0,
        lastReceivedCount: Int = 0,
        lastStoredCount: Int = 0,
        dispatchAttemptedCount: Int = 0,
        dispatchSuppressedCount: Int = 0,
        updatedAt: Date = Date()
    ) {
        self.connectionId = AgentChannelConnection.normalizedId(connectionId)
        self.transportId = AgentChannelConnection.normalizedId(transportId)
        self.provider = provider
        self.status = status
        self.severity = severity
        self.summary = summary
        self.detail = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.isRunning = isRunning
        self.receiveEnabled = receiveEnabled
        self.lastSuccessAt = lastSuccessAt
        self.lastFailureAt = lastFailureAt
        self.nextRetryAt = nextRetryAt
        self.consecutiveFailures = max(0, consecutiveFailures)
        self.lastReceivedCount = max(0, lastReceivedCount)
        self.lastStoredCount = max(0, lastStoredCount)
        self.dispatchAttemptedCount = max(0, dispatchAttemptedCount)
        self.dispatchSuppressedCount = max(0, dispatchSuppressedCount)
        self.updatedAt = updatedAt
    }

    var notificationIdentifier: String {
        "\(connectionId).\(transportId).\(status.rawValue)"
    }

    var shouldNotify: Bool {
        switch severity {
        case .info:
            return false
        case .warning, .error:
            return status != .disabled
        }
    }

    var dictionary: [String: Any] {
        var row: [String: Any] = [
            "connection_id": connectionId,
            "transport_id": transportId,
            "provider": provider.rawValue,
            "status": status.rawValue,
            "severity": severity.rawValue,
            "summary": summary,
            "is_running": isRunning,
            "receive_enabled": receiveEnabled,
            "consecutive_failures": consecutiveFailures,
            "last_received_count": lastReceivedCount,
            "last_stored_count": lastStoredCount,
            "dispatch_attempted_count": dispatchAttemptedCount,
            "dispatch_suppressed_count": dispatchSuppressedCount,
            "notification_identifier": notificationIdentifier,
            "should_notify": shouldNotify,
            "updated_at": Self.iso8601(updatedAt),
        ]
        if let detail, !detail.isEmpty {
            row["detail"] = detail
        }
        if let lastSuccessAt {
            row["last_success_at"] = Self.iso8601(lastSuccessAt)
        }
        if let lastFailureAt {
            row["last_failure_at"] = Self.iso8601(lastFailureAt)
        }
        if let nextRetryAt {
            row["next_retry_at"] = Self.iso8601(nextRetryAt)
        }
        return row
    }

    private static func iso8601(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}

extension Notification.Name {
    /// Posted by the shared health center when a transport's status or
    /// severity changes. The `object` is the new
    /// `AgentChannelTransportHealthState`.
    static let agentChannelTransportHealthChanged = Notification.Name("AgentChannelTransportHealthChanged")
}

/// What the shared center keeps across launches: the last state each
/// transport reported and when each connection last received a message.
struct AgentChannelTransportHealthMemory: Codable, Equatable, Sendable {
    var states: [String: AgentChannelTransportHealthState] = [:]
    var lastMessageAt: [String: Date] = [:]
}

actor AgentChannelTransportHealthCenter {
    static let shared = AgentChannelTransportHealthCenter(
        memoryFile: OsaurusPaths.agentChannels().appendingPathComponent("transport-health.json", isDirectory: false),
        announcesChanges: true
    )

    /// Message times closer together than this are not written to disk.
    static let messageTimeSaveInterval: TimeInterval = 60

    private var states: [String: AgentChannelTransportHealthState] = [:]
    private let memoryFile: URL?
    private let announcesChanges: Bool
    private lazy var memory: AgentChannelTransportHealthMemory = loadMemory()
    private var lastSavedMessageAt: [String: Date] = [:]

    init(memoryFile: URL? = nil, announcesChanges: Bool = false) {
        self.memoryFile = memoryFile
        self.announcesChanges = announcesChanges
    }

    @discardableResult
    func update(_ state: AgentChannelTransportHealthState) -> AgentChannelTransportHealthState {
        let key = Self.key(connectionId: state.connectionId, transportId: state.transportId)
        let previous = states[key]
        states[key] = state
        if previous?.status != state.status || previous?.severity != state.severity {
            memory.states[key] = state
            saveMemory()
            if announcesChanges {
                NotificationCenter.default.post(name: .agentChannelTransportHealthChanged, object: state)
            }
        }
        return state
    }

    /// The state each transport of a connection reported last, including
    /// ones from before this launch.
    func lastKnownStates(connectionId: String) -> [AgentChannelTransportHealthState] {
        let normalized = AgentChannelConnection.normalizedId(connectionId)
        return memory.states.values.filter { $0.connectionId == normalized }.sorted { $0.transportId < $1.transportId }
    }

    func noteMessageReceived(connectionId: String, at date: Date = Date()) {
        let normalized = AgentChannelConnection.normalizedId(connectionId)
        memory.lastMessageAt[normalized] = date
        let lastSaved = lastSavedMessageAt[normalized] ?? .distantPast
        guard date.timeIntervalSince(lastSaved) >= Self.messageTimeSaveInterval else { return }
        lastSavedMessageAt[normalized] = date
        saveMemory()
    }

    func lastMessageAt(connectionId: String) -> Date? {
        memory.lastMessageAt[AgentChannelConnection.normalizedId(connectionId)]
    }

    private func loadMemory() -> AgentChannelTransportHealthMemory {
        guard let memoryFile, let data = try? Data(contentsOf: memoryFile) else { return .init() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(AgentChannelTransportHealthMemory.self, from: data)) ?? .init()
    }

    private func saveMemory() {
        guard let memoryFile else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(memory) else { return }
        try? FileManager.default.createDirectory(
            at: memoryFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: memoryFile, options: .atomic)
    }

    func state(connectionId: String, transportId: String) -> AgentChannelTransportHealthState? {
        states[
            Self.key(
                connectionId: AgentChannelConnection.normalizedId(connectionId),
                transportId: AgentChannelConnection.normalizedId(transportId)
            )
        ]
    }

    func allStates(connectionId: String? = nil) -> [AgentChannelTransportHealthState] {
        let normalizedConnectionId = connectionId.map(AgentChannelConnection.normalizedId)
        return states.values
            .filter { state in
                guard let normalizedConnectionId else { return true }
                return state.connectionId == normalizedConnectionId
            }
            .sorted {
                if $0.connectionId == $1.connectionId {
                    return $0.transportId < $1.transportId
                }
                return $0.connectionId < $1.connectionId
            }
    }

    func clear(connectionId: String, transportId: String? = nil) {
        let normalizedConnectionId = AgentChannelConnection.normalizedId(connectionId)
        if let transportId {
            let key = Self.key(
                connectionId: normalizedConnectionId,
                transportId: AgentChannelConnection.normalizedId(transportId)
            )
            states.removeValue(forKey: key)
            memory.states.removeValue(forKey: key)
            saveMemory()
            return
        }
        states = states.filter { _, state in state.connectionId != normalizedConnectionId }
        memory.states = memory.states.filter { _, state in state.connectionId != normalizedConnectionId }
        memory.lastMessageAt.removeValue(forKey: normalizedConnectionId)
        saveMemory()
    }

    private static func key(connectionId: String, transportId: String) -> String {
        "\(connectionId)\u{1F}\(transportId)"
    }
}
