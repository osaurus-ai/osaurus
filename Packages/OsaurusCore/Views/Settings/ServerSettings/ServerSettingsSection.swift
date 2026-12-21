//
//  ServerSettingsSection.swift
//  osaurus
//
//  One section card on a Server sub-page. Each case is the `.id(...)` of
//  the card in `ServerSettingsTabContent`, the `subTab` settings search
//  routes to, and the page and header tab it lives on.
//

import SwiftUI

/// Order of `allCases` is the visual order of sections on each page, so
/// insert new cases where they should render.
enum ServerSettingsSection: String, CaseIterable, Hashable, Identifiable {
    case connection
    case authentication
    case cliAccess
    case routerSpend
    case accessKeys
    case requestLimits
    case globalProxy
    case sampling
    case tools
    case multimodal
    case runtime
    case concurrency
    case cache
    case decodePerformance
    case speculative
    case liveActivity
    case memorySafety
    case modelMemory
    case power
    case commandLineTool
    case codexSetup

    var id: String { rawValue }

    var page: ServerTab {
        switch self {
        case .connection, .authentication, .accessKeys, .cliAccess, .routerSpend, .requestLimits, .globalProxy:
            return .network
        case .sampling, .tools, .multimodal:
            return .generation
        case .runtime, .concurrency, .cache, .decodePerformance, .speculative, .liveActivity:
            return .performance
        case .memorySafety, .modelMemory, .power:
            return .memoryPower
        case .commandLineTool, .codexSetup:
            return .connectApps
        }
    }

    /// Sections edited through the page's draft and Save bar. The rest
    /// act immediately.
    var isSavedWithPage: Bool {
        switch self {
        case .accessKeys, .cliAccess, .routerSpend, .runtime, .liveActivity, .commandLineTool, .codexSetup:
            return false
        default:
            return true
        }
    }

    /// User-facing title of a draft section card.
    var title: String {
        switch self {
        case .connection: return L("Connection")
        case .authentication: return L("Authentication")
        case .accessKeys: return L("Access Keys")
        case .cliAccess: return L("Command-Line Tool Access")
        case .routerSpend: return L("Osaurus Router")
        case .requestLimits: return L("Request Limits")
        case .globalProxy: return L("Global Proxy")
        case .sampling: return L("Sampling Defaults")
        case .tools: return L("Tools & Templates")
        case .multimodal: return L("Multimodal")
        case .runtime: return L("Inference Runtime")
        case .concurrency: return L("Concurrency & Batching")
        case .cache: return L("Cache")
        case .decodePerformance: return L("Decode Performance")
        case .speculative: return L("Speculative Decoding")
        case .liveActivity: return L("Live Activity")
        case .memorySafety: return L("Memory Safety")
        case .modelMemory: return L("Model Memory")
        case .power: return L("Power & Sleep")
        case .commandLineTool: return L("Command Line Tool")
        case .codexSetup: return L("Use with Codex CLI")
        }
    }

    var icon: String {
        switch self {
        case .connection: return "network"
        case .authentication: return "key.horizontal"
        case .accessKeys: return "key"
        case .cliAccess: return "terminal"
        case .routerSpend: return "arrow.triangle.branch"
        case .requestLimits: return "shield.lefthalf.filled"
        case .globalProxy: return "shield.lefthalf.filled"
        case .sampling: return "slider.horizontal.3"
        case .tools: return "wrench.and.screwdriver"
        case .multimodal: return "photo.on.rectangle.angled"
        case .runtime: return "cpu"
        case .concurrency: return "gauge.with.dots.needle.bottom.0percent"
        case .cache: return "externaldrive.connected.to.line.below"
        case .decodePerformance: return "speedometer"
        case .speculative: return "bolt.horizontal"
        case .liveActivity: return "waveform.path.ecg"
        case .memorySafety: return "memorychip.fill"
        case .modelMemory: return "memorychip"
        case .power: return "powersleep"
        case .commandLineTool: return "terminal"
        case .codexSetup: return "chevron.left.forwardslash.chevron.right"
        }
    }
}

extension ServerSettingsSection {
    var tab: ServerSettingsTab {
        switch self {
        case .connection: return .connection
        case .authentication, .cliAccess, .routerSpend: return .authentication
        case .accessKeys: return .accessKeys
        case .requestLimits: return .requestLimits
        case .globalProxy: return .proxy
        case .sampling: return .sampling
        case .tools: return .tools
        case .multimodal: return .multimodal
        case .runtime: return .runtime
        case .concurrency: return .concurrency
        case .cache: return .cache
        case .decodePerformance: return .decode
        case .speculative: return .speculative
        case .liveActivity: return .liveActivity
        case .memorySafety: return .memorySafety
        case .modelMemory: return .modelMemory
        case .power: return .power
        case .commandLineTool: return .commandLineTool
        case .codexSetup: return .codex
        }
    }
}

/// A tab in a Server sub-page's header. Order of `allCases` is the tab
/// order on each page.
enum ServerSettingsTab: String, CaseIterable, Hashable, Identifiable, AnimatedTabItem {
    case connection
    case authentication
    case accessKeys
    case requestLimits
    case proxy
    case sampling
    case tools
    case multimodal
    case runtime
    case concurrency
    case cache
    case decode
    case speculative
    case liveActivity
    case memorySafety
    case modelMemory
    case power
    case commandLineTool
    case codex

    var id: String { rawValue }

    var sections: [ServerSettingsSection] {
        ServerSettingsSection.allCases.filter { $0.tab == self }
    }

    var page: ServerTab { sections[0].page }

    /// English title, the tab step in settings-search breadcrumbs.
    var catalogTitle: String {
        switch self {
        case .connection: return "Connection"
        case .authentication: return "Authentication"
        case .accessKeys: return "Access Keys"
        case .requestLimits: return "Request Limits"
        case .proxy: return "Proxy"
        case .sampling: return "Sampling"
        case .tools: return "Tools & Templates"
        case .multimodal: return "Multimodal"
        case .runtime: return "Inference Runtime"
        case .concurrency: return "Concurrency"
        case .cache: return "Cache"
        case .decode: return "Decode"
        case .speculative: return "Speculative"
        case .liveActivity: return "Live Activity"
        case .memorySafety: return "Memory Safety"
        case .modelMemory: return "Model Memory"
        case .power: return "Power & Sleep"
        case .commandLineTool: return "Command Line"
        case .codex: return "Codex CLI"
        }
    }

    var title: String {
        switch self {
        case .connection: return L("Connection")
        case .authentication: return L("Authentication")
        case .accessKeys: return L("Access Keys")
        case .requestLimits: return L("Request Limits")
        case .proxy: return L("Proxy")
        case .sampling: return L("Sampling")
        case .tools: return L("Tools & Templates")
        case .multimodal: return L("Multimodal")
        case .runtime: return L("Runtime")
        case .concurrency: return L("Concurrency")
        case .cache: return L("Cache")
        case .decode: return L("Decode")
        case .speculative: return L("Speculative")
        case .liveActivity: return L("Live Activity")
        case .memorySafety: return L("Memory Safety")
        case .modelMemory: return L("Model Memory")
        case .power: return L("Power & Sleep")
        case .commandLineTool: return L("Command Line")
        case .codex: return L("Codex CLI")
        }
    }
}

extension ServerTab {
    var sections: [ServerSettingsSection] {
        ServerSettingsSection.allCases.filter { $0.page == self }
    }

    var settingsTabs: [ServerSettingsTab] {
        ServerSettingsTab.allCases.filter { $0.page == self }
    }

    var hasSaveBar: Bool { sections.contains(where: \.isSavedWithPage) }
}
