//
//  AutomaticTopUpTimeoutTests.swift
//  OsaurusCoreTests
//
//  A model load waits for the automatic top-up, then goes on with the local files whether or not Hugging Face answered.
//  On a connection that hangs, three attempts of 60 seconds each kept a complete local model from loading for 3 minutes.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Automatic top-up does not hold up a load")
struct AutomaticTopUpTimeoutTests {
    private actor Requests {
        private(set) var timeouts: [TimeInterval] = []
        func record(_ request: URLRequest) { timeouts.append(request.timeoutInterval) }
    }

    /// Runs the top-up of a bundle that holds `config.json`, against a connection that hangs or one that lists that file.
    private func topUp(
        _ intent: ModelDownloadService.CompletenessIntent,
        hanging: Bool
    ) async throws -> (complete: Bool, marked: Bool, timeouts: [TimeInterval]) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("topup-timeout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("hello".utf8).write(to: directory.appendingPathComponent("config.json"))

        let requests = Requests()
        let service = HuggingFaceService(metadataRequest: { request in
            await requests.record(request)
            if hanging { throw URLError(.timedOut) }
            let listing = #"[{"path":"config.json","type":"file","size":5}]"#
            return (
                Data(listing.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!
            )
        })
        let complete = await ModelDownloadService.ensureComplete(
            for: MLXModel(id: "fixture/model", name: "model", description: "", downloadURL: ""),
            directory: directory,
            intent: intent,
            service: service
        )
        let marked = FileManager.default.fileExists(atPath: directory.appendingPathComponent(".topup_done").path)
        return (complete, marked, await requests.timeouts)
    }

    @Test("A load asks once, with a short limit, and tries again at the next load")
    func automaticGivesUpQuickly() async throws {
        let result = try await topUp(.automatic, hanging: true)
        #expect(result.timeouts == [ModelDownloadService.automaticListingTimeout])
        #expect(ModelDownloadService.automaticListingTimeout <= 10)
        #expect(!result.complete)
        #expect(!result.marked, "an unanswered check must not count as done")
    }

    @Test("Repair, which the user waits for on purpose, keeps its three attempts and the system's limit")
    func repairStaysPatient() async throws {
        let result = try await topUp(.explicitRepair, hanging: true)
        #expect(result.timeouts == [60, 60, 60])
        #expect(!result.complete)
    }

    @Test("With an answer the top-up is done and not repeated")
    func answeredTopUpIsMarked() async throws {
        let result = try await topUp(.automatic, hanging: false)
        #expect(result.timeouts.count == 1)
        #expect(result.complete)
        #expect(result.marked)
    }
}
