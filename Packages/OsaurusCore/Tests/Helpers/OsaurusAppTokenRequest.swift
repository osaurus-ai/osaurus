//
//  OsaurusAppTokenRequest.swift
//  OsaurusCoreTests
//

import Foundation

@testable import OsaurusCore

extension URLRequest {
    /// Presents the in-process app token, as Osaurus's own clients do, so a
    /// loopback request passes the gate on a locked route.
    mutating func presentOsaurusAppToken() {
        setValue(LocalAPIKeyPolicy.appSessionToken, forHTTPHeaderField: LocalAPIKeyPolicy.appTokenHeaderName)
    }
}

extension URLSession {
    /// `data(from:)` with the app token presented.
    func dataAsOsaurusApp(from url: URL) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url)
        request.presentOsaurusAppToken()
        return try await data(for: request)
    }
}
