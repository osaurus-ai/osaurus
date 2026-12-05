import Foundation
import XCTest

@testable import OsaurusTEE

/// Collateral is replayed from `Fixtures/collateral.json` at its recording time, so these tests
/// run offline. `OSAURUS_TEE_RECORD=1 swift test` re-records it from Intel's PCS.
final class TDXQuoteVerifierTests: XCTestCase {
    private struct Recording: Codable {
        struct Entry: Codable {
            var status: Int
            var headers: [String: String]
            var body: String
        }

        var now: Double
        var responses: [String: Entry]
    }

    private final class Recorder: @unchecked Sendable {
        let lock = NSLock()
        var responses: [String: Recording.Entry] = [:]

        func get(_ url: URL) throws -> TDXHTTPResponse {
            let response = try URLSessionCollateralFetcher.shared.get(url)
            lock.withLock {
                responses[url.absoluteString] = .init(
                    status: response.status, headers: response.headers,
                    body: response.body.base64EncodedString()
                )
            }
            return response
        }
    }

    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil))
        return try Data(contentsOf: url)
    }

    private func quote() throws -> Data {
        let hex = String(decoding: try fixture("model-quote.hex"), as: UTF8.self)
        return try XCTUnwrap(Data(hexString: hex.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    private func recording() throws -> Recording {
        try JSONDecoder().decode(Recording.self, from: fixture("collateral.json"))
    }

    private func replay(_ recording: Recording, tamper: ((String, inout TDXHTTPResponse) -> Void)? = nil)
        -> TDXHTTPGet
    {
        { url in
            guard let entry = recording.responses[url.absoluteString] else { throw URLError(.fileDoesNotExist) }
            var response = TDXHTTPResponse(
                status: entry.status, headers: entry.headers, body: Data(base64Encoded: entry.body) ?? Data()
            )
            tamper?(url.absoluteString, &response)
            return response
        }
    }

    func testRecordCollateral() throws {
        guard ProcessInfo.processInfo.environment["OSAURUS_TEE_RECORD"] == "1" else {
            throw XCTSkip("set OSAURUS_TEE_RECORD=1 to re-record collateral")
        }
        let recorder = Recorder()
        let now = Date()
        _ = try TDXQuoteVerifier.verifyBlocking(quote: quote(), now: now, get: { try recorder.get($0) })
        let out = Recording(now: now.timeIntervalSince1970.rounded(.down), responses: recorder.responses)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/collateral.json")
        try encoder.encode(out).write(to: path)
    }

    func testVerifiesRecordedQuote() throws {
        let rec = try recording()
        let quote = try quote()
        let verified = try TDXQuoteVerifier.verifyBlocking(
            quote: quote, now: Date(timeIntervalSince1970: rec.now), get: replay(rec)
        )
        XCTAssertFalse(verified.tcbStatus.isEmpty)
        XCTAssertEqual(verified.tdAttributes[0] & 1, 0)
        // The verified fields are the quote body's own bytes (TD report starts after the 48-byte header).
        XCTAssertEqual(verified.mrConfigID, quote.subdata(in: (48 + 184) ..< (48 + 232)))
        XCTAssertEqual(verified.rtMR[3], quote.subdata(in: (48 + 472) ..< (48 + 520)))
        XCTAssertEqual(verified.reportData, quote.subdata(in: (48 + 520) ..< (48 + 584)))
    }

    func testAsyncFormMatchesSync() async throws {
        let rec = try recording()
        let now = Date(timeIntervalSince1970: rec.now)
        let sync = try TDXQuoteVerifier.verifyBlocking(quote: quote(), now: now, get: replay(rec))
        let async = try await TDXQuoteVerifier.verify(quote: quote(), now: now, get: replay(rec))
        XCTAssertEqual(sync, async)
    }

    func testRejectsTamperedReportData() throws {
        let rec = try recording()
        var quote = try quote()
        quote[48 + 520] ^= 0x01
        XCTAssertThrowsError(
            try TDXQuoteVerifier.verifyBlocking(quote: quote, now: Date(timeIntervalSince1970: rec.now), get: replay(rec))
        ) { error in
            guard case TDXQuoteError.notVerified = error else { return XCTFail("\(error)") }
        }
    }

    func testRejectsExpiredCollateral() throws {
        let rec = try recording()
        let later = Date(timeIntervalSince1970: rec.now + 400 * 24 * 3600)
        XCTAssertThrowsError(try TDXQuoteVerifier.verifyBlocking(quote: quote(), now: later, get: replay(rec)))
    }

    func testRejectsTamperedCollateral() throws {
        let rec = try recording()
        let get = replay(rec) { url, response in
            guard url.contains("/tcb") else { return }
            var text = String(decoding: response.body, as: UTF8.self)
            text = text.replacingOccurrences(of: "UpToDate", with: "Revoked")
            response.body = Data(text.utf8)
        }
        XCTAssertThrowsError(
            try TDXQuoteVerifier.verifyBlocking(quote: quote(), now: Date(timeIntervalSince1970: rec.now), get: get)
        )
    }

    func testTransportFailureIsNotVerified() throws {
        XCTAssertThrowsError(try TDXQuoteVerifier.verifyBlocking(quote: quote(), get: { _ in throw URLError(.notConnectedToInternet) })) {
            error in
            guard case TDXQuoteError.notVerified = error else { return XCTFail("\(error)") }
        }
    }

    func testRejectsGarbage() {
        XCTAssertThrowsError(try TDXQuoteVerifier.verifyBlocking(quote: Data([1, 2, 3]), get: { _ in throw URLError(.badURL) }))
        XCTAssertThrowsError(try TDXQuoteVerifier.verifyBlocking(quote: Data(), get: { _ in throw URLError(.badURL) })) {
            XCTAssertEqual($0 as? TDXQuoteError, .invalidArguments)
        }
    }
}
