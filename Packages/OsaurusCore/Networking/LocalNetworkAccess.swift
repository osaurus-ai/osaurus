//
//  LocalNetworkAccess.swift
//  osaurus
//
//  Whether macOS lets Osaurus reach devices on the local network (System
//  Settings → Privacy & Security → Local Network). Sync's Same Network finds
//  devices with mDNS, which macOS drops without a word when the answer is no:
//  the core only logs "No route to host". There is no API that reads the
//  setting, so this asks Bonjour, which reports the denial: it advertises a
//  throwaway service and browses for it. Seeing any instance means allowed;
//  `kDNSServiceErr_PolicyDenied` means denied. The probe also raises macOS's
//  prompt when it hasn't been asked.
//

import Foundation
import Network
import dnssd
import os

enum LocalNetworkAccess {
    enum Status: Equatable, Sendable {
        /// Not known yet: never checked, sync off, or no answer in time (the prompt may be up).
        case unknown
        case allowed
        case denied
    }

    /// In `NSBonjourServices`; nothing else uses it.
    static let serviceType = "_osaurus-permission._tcp"
    static let timeout: Duration = .seconds(10)

    private static let log = Logger(subsystem: "ai.osaurus", category: "sync.localNetwork")

    /// What Bonjour said about a browse, as a status. Nil when it says nothing about access.
    static func status(bonjourError error: NWError) -> Status? {
        guard case .dns(let code) = error else { return nil }
        return code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) ? .denied : nil
    }

    /// Asks Bonjour once. `.unknown` after `timeout` without an answer.
    static func check(timeout: Duration = timeout) async -> Status {
        let probe = Probe()
        let status = await withCheckedContinuation { continuation in
            probe.start(timeout: timeout) { continuation.resume(returning: $0) }
        }
        log.notice("local network access: \(String(describing: status), privacy: .public)")
        return status
    }

    /// All its handlers run on `queue`, so `finished` needs no lock.
    private final class Probe: @unchecked Sendable {
        private let queue = DispatchQueue(label: "ai.osaurus.local-network-access")
        private var listener: NWListener?
        private var browser: NWBrowser?
        private var finished = false
        private var answer: ((Status) -> Void)?

        func start(timeout: Duration, _ answer: @escaping (Status) -> Void) {
            queue.async { [self] in
                self.answer = answer
                let parameters = NWParameters.tcp
                parameters.includePeerToPeer = false
                guard let listener = try? NWListener(using: parameters) else { return finish(.unknown) }
                listener.service = NWListener.Service(name: UUID().uuidString, type: LocalNetworkAccess.serviceType)
                listener.newConnectionHandler = { $0.cancel() }
                listener.stateUpdateHandler = { [self] state in
                    if case .failed(let error) = state { finish(LocalNetworkAccess.status(bonjourError: error) ?? .unknown) }
                }
                let browser = NWBrowser(for: .bonjour(type: LocalNetworkAccess.serviceType, domain: nil), using: parameters)
                browser.stateUpdateHandler = { [self] state in
                    switch state {
                    case .waiting(let error), .failed(let error):
                        if let status = LocalNetworkAccess.status(bonjourError: error) { finish(status) }
                    default: break
                    }
                }
                browser.browseResultsChangedHandler = { [self] results, _ in
                    if !results.isEmpty { finish(.allowed) }
                }
                self.listener = listener
                self.browser = browser
                listener.start(queue: queue)
                browser.start(queue: queue)
                let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
                queue.asyncAfter(deadline: .now() + seconds) { [self] in finish(.unknown) }
            }
        }

        private func finish(_ status: Status) {
            guard !finished else { return }
            finished = true
            listener?.cancel()
            browser?.cancel()
            listener = nil
            browser = nil
            answer?(status)
            answer = nil
        }
    }
}
