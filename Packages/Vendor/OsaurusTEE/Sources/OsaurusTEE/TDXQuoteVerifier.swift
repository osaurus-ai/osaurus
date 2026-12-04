import Foundation
import OsaurusTEEFFI

/// One collateral response, as the verifier's HTTP hook returns it.
public struct TDXHTTPResponse: Sendable, Equatable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String], body: Data) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

/// Synchronous GET used to fetch DCAP collateral. Called on the verifying thread, never the
/// main thread.
public typealias TDXHTTPGet = @Sendable (URL) throws -> TDXHTTPResponse

/// The TD report of a quote whose signature chain verified against Intel's production root.
/// Debug TDs never get this far.
public struct VerifiedTDXQuote: Sendable, Equatable {
    /// Intel's TCB status for the platform, e.g. `UpToDate` or `OutOfDate`.
    public let tcbStatus: String
    public let advisoryIDs: [String]
    public let tdAttributes: Data
    public let mrTD: Data
    public let mrConfigID: Data
    public let rtMR: [Data]
    public let reportData: Data

    public init(
        tcbStatus: String, advisoryIDs: [String], tdAttributes: Data, mrTD: Data, mrConfigID: Data,
        rtMR: [Data], reportData: Data
    ) {
        self.tcbStatus = tcbStatus
        self.advisoryIDs = advisoryIDs
        self.tdAttributes = tdAttributes
        self.mrTD = mrTD
        self.mrConfigID = mrConfigID
        self.rtMR = rtMR
        self.reportData = reportData
    }
}

public enum TDXQuoteError: Error, Equatable, CustomStringConvertible {
    case invalidArguments
    case notVerified(String)

    public var description: String {
        switch self {
        case .invalidArguments: return "invalid arguments"
        case .notVerified(let reason): return reason
        }
    }
}

public enum TDXQuoteVerifier {
    /// Intel's Provisioning Certification Service. Collateral is Intel-signed, so the source only
    /// affects availability, not trust.
    public static let intelPCS = URL(string: "https://api.trustedservices.intel.com")!

    /// Verifies `quote`, fetching collateral through `get`. Blocks while collateral downloads.
    public static func verifyBlocking(
        quote: Data,
        pccsURL: URL = intelPCS,
        now: Date = Date(),
        get: @escaping TDXHTTPGet = { try URLSessionCollateralFetcher.shared.get($0) }
    ) throws -> VerifiedTDXQuote {
        guard !quote.isEmpty else { throw TDXQuoteError.invalidArguments }
        let box = Unmanaged.passRetained(FetchContext(get: get))
        defer { box.release() }
        var out: UnsafeMutablePointer<CChar>?
        let rc = quote.withUnsafeBytes { raw -> Int32 in
            let base = raw.bindMemory(to: UInt8.self).baseAddress!
            return pccsURL.absoluteString.withCString { pccs in
                osaurus_tee_verify_quote(
                    base, raw.count, pccs, UInt64(max(0, now.timeIntervalSince1970)),
                    fetchTrampoline, box.toOpaque(), &out
                )
            }
        }
        defer { osaurus_tee_string_free(out) }
        guard rc != 2, let out else { throw TDXQuoteError.invalidArguments }
        return try decode(Data(String(cString: out).utf8))
    }

    /// Async form of `verifyBlocking`; runs the blocking work off the cooperative pool.
    public static func verify(
        quote: Data,
        pccsURL: URL = intelPCS,
        now: Date = Date(),
        get: @escaping TDXHTTPGet = { try URLSessionCollateralFetcher.shared.get($0) }
    ) async throws -> VerifiedTDXQuote {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try verifyBlocking(quote: quote, pccsURL: pccsURL, now: now, get: get)
                })
            }
        }
    }

    private static func decode(_ json: Data) throws -> VerifiedTDXQuote {
        guard let obj = try JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            throw TDXQuoteError.notVerified("malformed verifier output")
        }
        guard obj["ok"] as? Bool == true else {
            throw TDXQuoteError.notVerified(obj["error"] as? String ?? "quote not verified")
        }
        func field(_ key: String) throws -> Data {
            guard let hex = obj[key] as? String, let data = Data(hexString: hex) else {
                throw TDXQuoteError.notVerified("verifier output missing \(key)")
            }
            return data
        }
        return VerifiedTDXQuote(
            tcbStatus: obj["status"] as? String ?? "",
            advisoryIDs: obj["advisory_ids"] as? [String] ?? [],
            tdAttributes: try field("td_attributes"),
            mrTD: try field("mr_td"),
            mrConfigID: try field("mr_config_id"),
            rtMR: try (0 ..< 4).map { try field("rt_mr\($0)") },
            reportData: try field("report_data")
        )
    }
}

private final class FetchContext {
    let get: TDXHTTPGet
    init(get: @escaping TDXHTTPGet) { self.get = get }
}

private let fetchTrampoline: OsaurusTeeHttpGet = { ctx, url, response in
    guard let ctx, let url = URL(string: String(cString: url)) else { return 1 }
    let context = Unmanaged<FetchContext>.fromOpaque(ctx).takeUnretainedValue()
    guard let result = try? context.get(url) else { return 1 }
    osaurus_tee_response_set_status(response, UInt16(clamping: result.status))
    for (name, value) in result.headers {
        osaurus_tee_response_add_header(response, name, value)
    }
    result.body.withUnsafeBytes { raw in
        osaurus_tee_response_set_body(response, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
    }
    return 0
}

/// Default collateral transport: an ephemeral URLSession, no cookies or cache on disk.
public final class URLSessionCollateralFetcher: @unchecked Sendable {
    public static let shared = URLSessionCollateralFetcher()

    private let session: URLSession

    public init(timeout: TimeInterval = 15) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 2
        config.httpCookieStorage = nil
        session = URLSession(configuration: config)
    }

    public func get(_ url: URL) throws -> TDXHTTPResponse {
        let done = DispatchSemaphore(value: 0)
        var outcome: Result<TDXHTTPResponse, Error> = .failure(URLError(.unknown))
        session.dataTask(with: url) { data, response, error in
            defer { done.signal() }
            if let error {
                outcome = .failure(error)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                outcome = .failure(URLError(.badServerResponse))
                return
            }
            var headers: [String: String] = [:]
            for (key, value) in http.allHeaderFields {
                if let key = key as? String, let value = value as? String { headers[key] = value }
            }
            outcome = .success(TDXHTTPResponse(status: http.statusCode, headers: headers, body: data ?? Data()))
        }.resume()
        done.wait()
        return try outcome.get()
    }
}

extension Data {
    init?(hexString: String) {
        let chars = Array(hexString.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = Self.nibble(chars[i]), let lo = Self.nibble(chars[i + 1]) else { return nil }
            bytes.append(hi << 4 | lo)
            i += 2
        }
        self.init(bytes)
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case 48 ... 57: return c - 48
        case 97 ... 102: return c - 87
        case 65 ... 70: return c - 55
        default: return nil
        }
    }
}
