//
//  BrowserFixtureServer.swift
//  OsaurusCore — Native Browser Use
//
//  A tiny HTTP server on 127.0.0.1 that serves local HTML fixtures to the
//  real-WebKit smoke tests and the BrowserUseWebKit eval lane. Only those
//  callers start it; nothing in the app does.
//
//  Routes: `GET /<file>` from `root`, and
//  `GET /api/items?start=&count=&label=&delay=` which answers a JSON array
//  of strings after `delay` ms, so fixtures can exercise in-flight requests.
//

import Foundation
import Network

final class BrowserFixtureServer: @unchecked Sendable {
    let root: URL
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ai.osaurus.browser.fixture-server")

    init(root: URL) throws {
        self.root = root.standardizedFileURL
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters)
    }

    /// Starts listening and returns the base URL (`http://127.0.0.1:<port>/`).
    func start() async throws -> URL {
        let resumed = LockedFlag()
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    if resumed.set() { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let error):
                    if resumed.set() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
            listener.start(queue: queue)
        }
        guard let url = URL(string: "http://127.0.0.1:\(port)/") else { throw URLError(.badURL) }
        return url
    }

    func stop() {
        listener.cancel()
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8),
                let line = request.split(separator: "\r\n").first
            else {
                connection.cancel()
                return
            }
            let parts = line.split(separator: " ")
            let target = parts.count > 1 ? String(parts[1]) : "/"
            let components = URLComponents(string: "http://127.0.0.1" + target)
            let path = components?.path ?? "/"
            let query = Dictionary(
                (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            if path == "/api/items" {
                let start = Int(query["start"] ?? "") ?? 1
                let count = min(200, max(0, Int(query["count"] ?? "") ?? 3))
                let label = query["label"] ?? "Item"
                let items = (0 ..< count).map { "\(label) \(start + $0)" }
                let body = (try? JSONSerialization.data(withJSONObject: items)) ?? Data("[]".utf8)
                let delay = min(10_000, max(0, Int(query["delay"] ?? "") ?? 0))
                self.queue.asyncAfter(deadline: .now() + .milliseconds(delay)) {
                    self.respond(connection, status: "200 OK", type: "application/json", body: body)
                }
                return
            }
            let relative = path == "/" ? "index.html" : String(path.dropFirst())
            let file = self.root.appendingPathComponent(relative).standardizedFileURL
            guard file.path.hasPrefix(self.root.path + "/"), let body = try? Data(contentsOf: file) else {
                self.respond(connection, status: "404 Not Found", type: "text/plain", body: Data("not found".utf8))
                return
            }
            let type =
                switch file.pathExtension.lowercased() {
                case "html", "htm": "text/html; charset=utf-8"
                case "js": "text/javascript"
                case "css": "text/css"
                case "json": "application/json"
                default: "application/octet-stream"
                }
            self.respond(connection, status: "200 OK", type: type, body: body)
        }
    }

    private func respond(_ connection: NWConnection, status: String, type: String, body: Data) {
        let head =
            "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(
            content: Data(head.utf8) + body,
            completion: .contentProcessed { _ in connection.cancel() })
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false

    /// True the first time only.
    func set() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isSet { return false }
        isSet = true
        return true
    }
}
