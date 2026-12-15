//
//  WebSearchTools.swift
//  osaurus
//
//  Native web-search tool surface — exactly two tools, tuned for both local
//  and frontier callers:
//
//    - `web_search` — always-loaded baseline built-in. One required param
//      (`query`); optional `category` accepted as an open string so the
//      schema never depends on which providers are configured (baseline
//      schemas must be byte-stable across composes for KV-prefix reuse).
//      Execution validates the category against the live provider set.
//    - `search_and_extract` — dynamic built-in (loaded via capabilities);
//      search plus Readability extraction of the top results.
//
//  Weak-caller contract: never fail the call over a malformed argument.
//  Unknown categories fall back to web with a warning, string numbers are
//  accepted, time-range variants are normalized, unknown fields are ignored.
//

import Foundation

// MARK: - Shared argument sanitization

enum WebSearchArgs {
    /// Canonicalize a time-range value: "d"/"day" -> "d", "week" -> "w", etc.
    /// Invalid values return nil and append a warning.
    static func sanitizeTimeRange(_ raw: Any?, warnings: inout [String]) -> String? {
        guard let s = (raw as? String)?.trimmingCharacters(in: .whitespaces).lowercased(), !s.isEmpty
        else { return nil }
        switch s {
        case "d", "day": return "d"
        case "w", "week": return "w"
        case "m", "month": return "m"
        case "y", "year": return "y"
        default:
            warnings.append("Ignored invalid time_range '\(s)'; expected d, w, m, or y.")
            return nil
        }
    }

    /// Validate a region code ("xx-yy"). Invalid values return nil + warning.
    static func sanitizeRegion(_ raw: Any?, warnings: inout [String]) -> String? {
        guard let s = (raw as? String)?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if s.range(of: "^[A-Za-z]{2}-[A-Za-z]{2}$", options: .regularExpression) != nil {
            return s.lowercased()
        }
        warnings.append("Ignored invalid region '\(s)'; expected format 'xx-yy' (e.g. 'us-en').")
        return nil
    }

    /// Resolve a requested category against what's actually available.
    /// Unknown categories fall back to web with a warning instead of erroring.
    static func sanitizeCategory(
        _ raw: Any?,
        available: [String],
        warnings: inout [String]
    ) -> String {
        guard let s = (raw as? String)?.trimmingCharacters(in: .whitespaces).lowercased(), !s.isEmpty
        else { return SearchCategory.web }
        if available.contains(s) { return s }
        // Common synonyms local models produce.
        let synonyms: [String: String] = [
            "websearch": SearchCategory.web, "general": SearchCategory.web,
            "article": SearchCategory.news, "articles": SearchCategory.news,
            "image": SearchCategory.images, "img": SearchCategory.images,
            "photo": SearchCategory.images, "photos": SearchCategory.images,
        ]
        if let mapped = synonyms[s], available.contains(mapped) { return mapped }
        warnings.append(
            "Ignored unknown category '\(s)'; searched the web instead. "
                + "Available: \(available.joined(separator: ", "))."
        )
        return SearchCategory.web
    }

    static func optionalTrimmedString(_ raw: Any?) -> String? {
        guard let s = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty
        else { return nil }
        return s
    }
}

// MARK: - Result formatting

/// Smaller searches on a turn of the owner's phone call
/// (`ChatExecutionContext.isVoiceCall`, MOBILE_PROTOCOL §6.5). A local model
/// reads every token a tool returns before it can answer (about 1,000 a
/// second on a 9B model), so three extracted pages, ~10K tokens, held a
/// spoken reply back ten seconds; and a spoken reply only needs the gist.
enum VoiceCallSearch {
    static var isActive: Bool { ChatExecutionContext.isVoiceCall }
    /// `web_search` hits, at most.
    static let webResults = 5
    /// `search_and_extract`: results, pages extracted by default and at most.
    static let extractResults = 3
    static let extractCount = 1
    static let maxExtractCount = 2
    /// Page text kept per extracted page.
    static let pageCharacters = 4_000

    /// Page text kept per page on this turn.
    static var pageLimit: Int { isActive ? pageCharacters : SearchReadability.maxMarkdownCharacters }
}

enum WebSearchResultFormatter {
    /// Cap snippet length so local models don't drown in tokens; frontier
    /// callers still get the full structure.
    static let maxSnippetLength = 400

    static func resultsPayload(
        request: SearchRequest,
        outcome: SearchEngineOutcome
    ) -> [String: Any] {
        let candidateURLs = outcome.hits.prefix(3).map(\.url).filter { !$0.isEmpty }
        var out: [String: Any] = [
            "query": request.query,
            "category": request.category,
            "provider": outcome.provider ?? "",
            "results": outcome.hits.enumerated().map { index, hit -> [String: Any] in
                var d = hit.toDict(rank: index + 1)
                if let snippet = d["snippet"] as? String, snippet.count > maxSnippetLength {
                    d["snippet"] = String(snippet.prefix(maxSnippetLength)) + "…"
                }
                return d
            },
            "count": outcome.hits.count,
        ]
        // On a call the snippets are usually enough; pointing at the page
        // fetch sent a local model on to read three whole pages.
        if !VoiceCallSearch.isActive {
            out["next_action"] = [
                "tool": "search_and_extract",
                "instruction":
                    "Pass a selected result URL in `url` to retrieve its actual page text or raw CSV/JSON before processing or charting it. Do not rephrase the discovery query.",
                "candidate_urls": candidateURLs,
            ]
        }
        if outcome.hits.count == request.maxResults {
            out["next_offset"] = request.offset + request.maxResults
        }
        return out
    }

    /// Stamp the source classification (premium / custom / free) and hosted
    /// fallback state onto a success payload so the tool-call UI and logs can
    /// distinguish who served the results. Billing detail stays out of the
    /// model-facing payload — the Credits UI reads it from the account service.
    static func applySourceMetadata(_ payload: inout [String: Any], run: HostedFirstSearchResult) {
        payload["search_source"] = run.source.rawValue
        if let reason = run.hostedFallbackReason {
            payload["premium_fallback"] = reason
        }
    }

    /// Actionable hint for a NO_RESULTS failure — differs depending on
    /// whether any API provider is configured, since "add a provider" is
    /// useless advice when the user already has one and it just failed.
    static func noResultsHint(hasConfiguredAPIProvider: Bool) -> String {
        if hasConfiguredAPIProvider {
            return
                "Tried the configured providers and built-in fallbacks. Try a broader query, "
                + "or check in Settings → Web Search that the API keys are still valid."
        }
        return
            "Try a broader query or drop site:/filetype:/time_range. For better results, "
            + "add a search provider in Settings → Web Search."
    }

    static func noResultsFailure(
        tool: String,
        request: SearchRequest,
        outcome: SearchEngineOutcome,
        warnings: [String],
        hasConfiguredAPIProvider: Bool
    ) -> String {
        var metadata: [String: Any] = [
            "query": request.query,
            "attempts": outcome.attempts.map { $0.toDict() },
            "hint": noResultsHint(hasConfiguredAPIProvider: hasConfiguredAPIProvider),
        ]
        if !warnings.isEmpty { metadata["warnings"] = warnings }
        return ToolEnvelope.failure(
            kind: .notFound,
            message: "No results from any search provider.",
            tool: tool,
            retryable: true,
            metadata: metadata
        )
    }
}

// MARK: - web_search

final class WebSearchTool: OsaurusTool, @unchecked Sendable {
    let name = "web_search"
    let description =
        "Discover relevant web sources. Just pass `query`; results come from the user's "
        + "configured search providers with automatic fallback. Returns ranked titles, URLs, "
        + "and snippets only — it does not fetch page bodies or downloadable data. Once you "
        + "select a source, retrieve its content with `search_and_extract` (pass the chosen "
        + "URLs). Do not keep rephrasing `web_search` when you need source content, and do "
        + "not invent fetch tools — `search_and_extract` IS the fetch tool."

    // Immutable by design: `web_search` is an always-loaded baseline tool, so
    // its schema is part of every composed prompt's static prefix. Deriving
    // any part of it from provider/Keychain state (which resolves on a
    // background probe and changes with settings) would rewrite the tokenizer
    // prefix between composes and invalidate KV-cache reuse for the whole
    // conversation. `category` is therefore an open string — no
    // provider-derived enum — and execution validates it against the live
    // provider set, falling back to web with a warning.
    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "properties": .object([
            "query": .object([
                "type": .string("string"),
                "description": .string("Plain-language search query."),
            ]),
            "max_results": .object([
                "type": .string("integer"),
                "description": .string("How many results (1-50). Default 10."),
            ]),
            "time_range": .object([
                "type": .string("string"),
                "enum": .array([.string("d"), .string("w"), .string("m"), .string("y")]),
                "description": .string("Recency: d=day, w=week, m=month, y=year. Omit for any time."),
            ]),
            "site": .object([
                "type": .string("string"),
                "description": .string("Restrict to a domain (e.g. 'arxiv.org')."),
            ]),
            "filetype": .object([
                "type": .string("string"),
                "description": .string("Restrict to a file type (e.g. 'pdf')."),
            ]),
            "offset": .object([
                "type": .string("integer"),
                "description": .string("Pagination offset. Default 0."),
            ]),
            "region": .object([
                "type": .string("string"),
                "description": .string("Region code 'xx-yy' (e.g. 'us-en'). Omit for global."),
            ]),
            "category": .object([
                "type": .string("string"),
                "description": .string(
                    "What to search: web (default), news, images, or a "
                        + "provider-specific category. Unsupported values fall back to web."
                ),
            ]),
        ]),
        "required": .array([.string("query")]),
        "additionalProperties": .bool(false),
    ])

    /// Cancellation audit: the body is one hosted-first search
    /// (`SearchProviderManager.runHostedFirstSearch`) whose backends are
    /// contractually cancellation-friendly (`SearchBackend` doc: URLSession
    /// async APIs, which propagate task cancellation and throw
    /// `CancellationError`). The body performs no detached work and returns
    /// only after that call completes or throws, so an owning spawned run can
    /// abort and drain it.
    var canExposeToSpawnedOperation: Bool { true }

    func spawnedOperationCancellationSupport(
        argumentsJSON _: String
    ) -> SpawnedOperationCancellationSupport {
        .cooperative
    }

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let queryReq = requireString(args, "query", expected: "non-empty search query", tool: name)
        guard case .value(let queryRaw) = queryReq else { return queryReq.failureEnvelope ?? "" }
        let query = queryRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "Argument `query` must not be whitespace-only.",
                field: "query",
                expected: "non-empty search query",
                tool: name
            )
        }

        var warnings: [String] = []
        let available = await SearchProviderManager.shared.availableCategories()
        let category = WebSearchArgs.sanitizeCategory(
            args["category"],
            available: available,
            warnings: &warnings
        )
        let timeRange = WebSearchArgs.sanitizeTimeRange(args["time_range"], warnings: &warnings)
        let region = WebSearchArgs.sanitizeRegion(args["region"], warnings: &warnings)
        let maxCap = category == SearchCategory.images ? 100 : 50
        let defaultMax = category == SearchCategory.images ? 20 : 10
        let callCap =
            VoiceCallSearch.isActive && category != SearchCategory.images ? VoiceCallSearch.webResults : maxCap
        let maxResults = max(1, min(ArgumentCoercion.int(args["max_results"]) ?? defaultMax, maxCap, callCap))
        let offset = max(0, ArgumentCoercion.int(args["offset"]) ?? 0)

        let request = SearchRequest(
            query: query,
            category: category,
            maxResults: maxResults,
            offset: offset,
            site: WebSearchArgs.optionalTrimmedString(args["site"]),
            filetype: WebSearchArgs.optionalTrimmedString(args["filetype"]),
            // News defaults to the last week so stale results don't read as news.
            timeRange: timeRange ?? (category == SearchCategory.news ? "w" : nil),
            region: region
        )

        // One stable idempotency key per logical tool call: hosted retries of
        // this call can never double-charge or double-consume a free slot.
        let idempotencyKey = UUID().uuidString
        let run = await SearchProviderManager.shared.runHostedFirstSearch(
            request, idempotencyKey: idempotencyKey)
        let outcome = run.outcome
        if outcome.hits.isEmpty {
            let hasAPIProvider = await SearchProviderManager.shared.hasConfiguredAPIProvider
            return WebSearchResultFormatter.noResultsFailure(
                tool: name,
                request: request,
                outcome: outcome,
                warnings: warnings,
                hasConfiguredAPIProvider: hasAPIProvider
            )
        }
        var payload = WebSearchResultFormatter.resultsPayload(request: request, outcome: outcome)
        WebSearchResultFormatter.applySourceMetadata(&payload, run: run)
        return ToolEnvelope.success(
            tool: name,
            result: payload,
            warnings: warnings.isEmpty ? nil : warnings
        )
    }
}

// MARK: - search_and_extract

final class SearchAndExtractTool: OsaurusTool, @unchecked Sendable {
    private static let inlineStructuredCharacterLimit = 8_000

    let name = "search_and_extract"
    let description =
        "Fetch a URL and return its page text or data (raw CSV/TSV/JSON preserved; large "
        + "structured data comes back as a compact `data_ref` for `render_chart`). After "
        + "`web_search`, pass the chosen result's URL in `url` — never search for the URL. With no "
        + "URL, `query` searches and extracts the top results in one step. When you answer from "
        + "what it returns, name the site. Web only: for files in the working folder use "
        + "`file_search` / `file_read`."

    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "properties": .object([
            "query": .object([
                "type": .string("string"),
                "description": .string(
                    "Plain-language search query. Use only when no source URL is known."
                ),
            ]),
            "url": .object([
                "type": .string("string"),
                "description": .string(
                    "Direct http(s) source URL to fetch. Preferred after web_search."
                ),
            ]),
            "urls": .object([
                "type": .string("array"),
                "items": .object(["type": .string("string")]),
                "maxItems": .number(5),
                "description": .string("Up to 5 direct http(s) source URLs to fetch."),
            ]),
            "max_results": .object([
                "type": .string("integer"),
                "description": .string("How many search results (1-20). Default 5."),
            ]),
            "extract_count": .object([
                "type": .string("integer"),
                "description": .string("How many of the top results to extract. Default 3."),
            ]),
            "time_range": .object([
                "type": .string("string"),
                "enum": .array([.string("d"), .string("w"), .string("m"), .string("y")]),
                "description": .string("Recency filter."),
            ]),
            "site": .object([
                "type": .string("string"),
                "description": .string("Restrict to a domain."),
            ]),
            "filetype": .object([
                "type": .string("string"),
                "description": .string("Restrict to a file type."),
            ]),
            "timeout": .object([
                "type": .string("number"),
                "description": .string("Per-page extraction timeout in seconds. Default 25."),
            ]),
        ]),
        "additionalProperties": .bool(false),
    ])

    /// Cancellation audit: search rides the same cancellation-friendly
    /// URLSession-async backend contract as `web_search`; per-page extraction
    /// uses a bounded ephemeral `URLSession` with an explicit timeout that is
    /// invalidated-and-cancelled on scope exit (`SearchReadability.extract`),
    /// and `enrichedResults` checks `Task.isCancelled` before every
    /// extraction. No detached work survives the body's return.
    var canExposeToSpawnedOperation: Bool { true }

    func spawnedOperationCancellationSupport(
        argumentsJSON _: String
    ) -> SpawnedOperationCancellationSupport {
        .cooperative
    }

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        var directURLs: [String] = []
        if let url = WebSearchArgs.optionalTrimmedString(args["url"]) {
            directURLs.append(url)
        }
        if let urls = args["urls"] as? [Any] {
            directURLs.append(contentsOf: urls.compactMap(WebSearchArgs.optionalTrimmedString))
        }
        let bounded = Self.boundedDirectURLs(directURLs)
        directURLs = bounded.kept

        let query = WebSearchArgs.optionalTrimmedString(args["query"])
        guard !directURLs.isEmpty || query != nil else {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "Provide a direct `url`/`urls` value or a non-empty `query`.",
                expected: "url, urls, or query",
                tool: name
            )
        }

        let timeout: TimeInterval = {
            if let n = args["timeout"] as? NSNumber { return n.doubleValue }
            if let s = args["timeout"] as? String, let d = Double(s) { return d }
            return 25
        }()

        if !directURLs.isEmpty {
            // Hosted extraction first when premium search is on. Raw
            // CSV/TSV/JSON endpoints stay local: the structured-data pipeline
            // (data_refs, render_chart handoff) needs the untouched payload,
            // which hosted extraction does not preserve.
            var hostedTexts: [String: (title: String?, text: String)] = [:]
            if !directURLs.contains(where: Self.looksLikeStructuredData) {
                let idempotencyKey = UUID().uuidString
                if let hosted = await SearchProviderManager.shared.hostedExtract(
                    urls: directURLs, idempotencyKey: idempotencyKey)
                {
                    // Only pages that actually returned content were billed;
                    // failed URLs fall back to local Readability per URL.
                    for page in hosted.pages where page.succeeded {
                        if let text = page.text, !text.isEmpty {
                            hostedTexts[page.url.lowercased()] = (page.title, text)
                        }
                    }
                }
            }
            let hits = directURLs.map {
                SearchHit(title: $0, url: $0, snippet: "", engine: "direct_url")
            }
            // On a call, as many pages as a call's search extracts at most;
            // the rest are listed without their text.
            let results = await enrichedResults(
                hits: hits,
                extractCount: VoiceCallSearch.isActive
                    ? min(directURLs.count, VoiceCallSearch.maxExtractCount) : directURLs.count,
                timeout: timeout,
                hostedTexts: hostedTexts
            )
            var payload: [String: Any] = [
                "mode": "direct_url",
                "provider": "direct_url",
                "results": results,
            ]
            if !hostedTexts.isEmpty {
                payload["extract_source"] = "premium"
            }
            if !bounded.dropped.isEmpty {
                payload["dropped_urls"] = bounded.dropped
            }
            return Self.extractionEnvelope(
                payload: payload,
                warnings: bounded.dropped.isEmpty
                    ? nil
                    : [Self.droppedURLsWarning(bounded.dropped)])
        }

        var warnings: [String] = []
        let timeRange = WebSearchArgs.sanitizeTimeRange(args["time_range"], warnings: &warnings)
        let onCall = VoiceCallSearch.isActive
        let maxResults = max(
            1, min(ArgumentCoercion.int(args["max_results"]) ?? 5, onCall ? VoiceCallSearch.extractResults : 20))
        let extractCount = max(
            1,
            min(
                ArgumentCoercion.int(args["extract_count"]) ?? (onCall ? VoiceCallSearch.extractCount : 3),
                onCall ? VoiceCallSearch.maxExtractCount : maxResults,
                maxResults
            )
        )
        let request = SearchRequest(
            query: query ?? "",
            category: SearchCategory.web,
            maxResults: maxResults,
            site: WebSearchArgs.optionalTrimmedString(args["site"]),
            filetype: WebSearchArgs.optionalTrimmedString(args["filetype"]),
            timeRange: timeRange
        )

        // Query mode rides a single billed hosted request: search plus text
        // extraction in one call (spec section 3), falling back to the local
        // cascade + Readability when the hosted attempt cannot serve it.
        let idempotencyKey = UUID().uuidString
        let run = await SearchProviderManager.shared.runHostedFirstSearch(
            request,
            idempotencyKey: idempotencyKey,
            extractTextMaxCharacters: VoiceCallSearch.pageLimit
        )
        let outcome = run.outcome
        if outcome.hits.isEmpty {
            let hasAPIProvider = await SearchProviderManager.shared.hasConfiguredAPIProvider
            return WebSearchResultFormatter.noResultsFailure(
                tool: name,
                request: request,
                outcome: outcome,
                warnings: warnings,
                hasConfiguredAPIProvider: hasAPIProvider
            )
        }

        var payload = WebSearchResultFormatter.resultsPayload(request: request, outcome: outcome)
        payload.removeValue(forKey: "next_action")
        payload["mode"] = "search_and_extract"
        payload["results"] = await enrichedResults(
            hits: outcome.hits,
            extractCount: extractCount,
            timeout: timeout,
            hostedTexts: run.hostedTextByURL.mapValues { (title: String?.none, text: $0) }
        )
        WebSearchResultFormatter.applySourceMetadata(&payload, run: run)

        return Self.extractionEnvelope(
            payload: payload,
            warnings: warnings.isEmpty ? nil : warnings
        )
    }

    /// Turn per-result extraction statuses into an honest tool-level result.
    ///
    /// `search_and_extract` promises retrieved page content, not another list
    /// of discovery URLs.  A request where every attempted extraction was a
    /// challenge/timeout/empty page therefore did not succeed.  Returning an
    /// `ok:true` envelope for that case used to reset the agent loop's
    /// discovery budget and let Gemma/Qwen families search, load capabilities,
    /// and reason indefinitely from snippets while believing retrieval had
    /// progressed.
    ///
    /// Partial success remains a success: the model gets every result plus
    /// explicit counts and can use whichever sources were actually retrieved.
    /// Total failure preserves the complete search/extraction payload as
    /// metadata. Challenge/content-policy failures are non-retryable as-is;
    /// transport failures remain retryable so a transient outage is not
    /// mislabeled as a permanent source contract.
    /// At most this many direct URLs are fetched in one call.
    static let maxDirectURLs = 5

    /// De-duplicate and bound the direct URL list, returning what was kept
    /// AND what was dropped: a silent `prefix(5)` had the model report
    /// "pages 6 and 7 returned nothing" for URLs that were never fetched.
    static func boundedDirectURLs(_ urls: [String]) -> (kept: [String], dropped: [String]) {
        var seen: Set<String> = []
        let unique = urls.filter { seen.insert($0).inserted }
        return (Array(unique.prefix(maxDirectURLs)), Array(unique.dropFirst(maxDirectURLs)))
    }

    static func droppedURLsWarning(_ dropped: [String]) -> String {
        "Only the first \(maxDirectURLs) URLs were fetched; \(dropped.count) not fetched "
            + "(see `dropped_urls`) — call again with those to fetch them."
    }

    static func extractionEnvelope(
        payload rawPayload: [String: Any],
        warnings: [String]? = nil
    ) -> String {
        var payload = rawPayload
        let results = payload["results"] as? [[String: Any]] ?? []
        let attempted = results.filter { $0["extract_status"] != nil }
        let extractedCount = results.filter { ($0["extracted"] as? Bool) == true }.count
        let failedCount = attempted.filter { ($0["extracted"] as? Bool) != true }.count

        payload["extraction_attempted_count"] = attempted.count
        payload["extracted_count"] = extractedCount
        payload["extraction_failed_count"] = failedCount

        guard extractedCount > 0 else {
            let statuses = attempted.compactMap { $0["extract_status"] as? String }
            let transientStatuses: Set<String> = [
                SearchExtractionStatus.fetchFailed.rawValue,
                SearchExtractionStatus.timeout.rawValue,
            ]
            let hasTransientFailure = statuses.contains { transientStatuses.contains($0) }
            let allTimedOut = !statuses.isEmpty
                && statuses.allSatisfy { $0 == SearchExtractionStatus.timeout.rawValue }
            let retryable = hasTransientFailure || attempted.isEmpty

            var metadata = payload
            metadata["next_action"] = [
                "instruction": retryable
                    ? "A transient retrieval failure occurred. Retry once or choose a materially different retrievable source; if retrieval still fails, report the blocker. Do not claim these pages were inspected."
                    : "Choose a materially different retrievable source or report that page retrieval is blocked. Do not claim these pages were inspected.",
            ]
            if let warnings, !warnings.isEmpty { metadata["warnings"] = warnings }

            return ToolEnvelope.failure(
                kind: allTimedOut ? .timeout : .executionError,
                message:
                    "No page content was retrieved from any attempted source. The returned URLs/snippets are discovery results, not inspected page evidence. Change the source or retrieval method, or report that retrieval is blocked; do not claim these pages were read.",
                tool: "search_and_extract",
                retryable: retryable,
                metadata: metadata
            )
        }

        return ToolEnvelope.success(
            tool: "search_and_extract",
            result: payload,
            warnings: warnings
        )
    }

    /// Raw structured-data endpoints (CSV/TSV/JSON) must be extracted locally
    /// so the data_ref/render_chart pipeline gets the untouched payload.
    static func looksLikeStructuredData(_ url: String) -> Bool {
        guard let parsed = URL(string: url) else { return false }
        return ["csv", "tsv", "json"].contains(parsed.pathExtension.lowercased())
    }

    private func enrichedResults(
        hits: [SearchHit],
        extractCount: Int,
        timeout: TimeInterval,
        hostedTexts: [String: (title: String?, text: String)] = [:]
    ) async -> [[String: Any]] {
        var enriched: [[String: Any]] = []
        for (index, hit) in hits.enumerated() {
            var entry = hit.toDict(rank: index + 1)
            // On a call the snippets stay as short as web_search's.
            let cap = WebSearchResultFormatter.maxSnippetLength
            if VoiceCallSearch.isActive, let snippet = entry["snippet"] as? String, snippet.count > cap {
                entry["snippet"] = String(snippet.prefix(cap)) + "…"
            }
            let shouldExtract = index < extractCount && !hit.url.isEmpty && !Task.isCancelled
            // Hosted-extracted pages skip the local fetch entirely; structured
            // endpoints never use hosted text (see `looksLikeStructuredData`).
            if shouldExtract,
                !Self.looksLikeStructuredData(hit.url),
                let hosted = hostedTexts[hit.url.lowercased()],
                !hosted.text.isEmpty
            {
                if let title = hosted.title, !title.isEmpty { entry["title"] = title }
                let (text, truncated) = SearchDiagnostics.truncate(
                    hosted.text, maxCharacters: VoiceCallSearch.pageLimit)
                entry["extract_status"] = SearchExtractionStatus.ok.rawValue
                entry["extracted"] = true
                entry["extract_source"] = "premium"
                entry["markdown"] = text
                entry["truncated"] = truncated
                entry["word_count"] = text.split(whereSeparator: \.isWhitespace).count
                enriched.append(entry)
                continue
            }
            if shouldExtract {
                let extraction = await SearchReadability.extract(url: hit.url, timeout: timeout)
                if let title = extraction.title, !title.isEmpty { entry["title"] = title }
                if let canonicalURL = extraction.canonicalURL, !canonicalURL.isEmpty {
                    entry["canonical_url"] = canonicalURL
                }
                entry["extract_status"] = extraction.status.rawValue
                entry["word_count"] = extraction.wordCount
                if let total = extraction.totalWordCount {
                    entry["word_count_total"] = total
                }
                entry["extracted"] = extraction.extracted
                if extraction.extracted {
                    if let structuredData = extraction.structuredData,
                        let structuredFormat = extraction.structuredFormat,
                        structuredData.count > Self.inlineStructuredCharacterLimit,
                        let dataRef = await SearchStructuredDataStore.shared.store(
                            raw: structuredData,
                            format: structuredFormat,
                            sourceURL: extraction.canonicalURL ?? hit.url,
                            sessionId: ChatExecutionContext.currentSessionId
                        )
                    {
                        entry["data_ref"] = dataRef
                        entry["format"] = structuredFormat
                        entry["character_count"] = structuredData.count
                        entry["content_omitted_from_prompt"] = true
                        entry["truncated"] = false

                        if structuredFormat == "json" {
                            let descriptors = SearchStructuredDataInspector.jsonArrayDescriptors(
                                structuredData
                            )
                            entry["structure"] = descriptors.map(\.payload)
                            if let suggestion = SearchStructuredDataInspector.suggestedJSONChart(
                                descriptors: descriptors
                            ) {
                                entry["next_action"] = [
                                    "tool": "render_chart",
                                    "arguments": suggestion.toolArguments(
                                        dataRef: dataRef,
                                        title: entry["title"] as? String
                                    ),
                                    "instruction":
                                        "Call render_chart with these arguments; it reads the raw data_ref directly. Do not copy the raw payload through the model.",
                                ]
                            }
                        } else {
                            let separator: Character = structuredFormat == "tsv" ? "\t" : ","
                            let metadata = SearchStructuredDataInspector.delimitedMetadata(
                                structuredData,
                                separator: separator,
                                format: structuredFormat,
                                dataRef: dataRef
                            )
                            entry["columns"] = metadata.columns
                            entry["row_count"] = metadata.rowCount
                            if let nextAction = metadata.nextAction {
                                entry["next_action"] = nextAction
                            }
                        }
                    } else if VoiceCallSearch.isActive {
                        let (text, cut) = SearchDiagnostics.truncate(
                            extraction.markdown, maxCharacters: VoiceCallSearch.pageLimit)
                        entry["markdown"] = text
                        entry["truncated"] = extraction.truncated || cut
                        if cut {
                            // What the model actually gets; the page's own count
                            // stays as the total.
                            entry["word_count"] = text.split(whereSeparator: \.isWhitespace).count
                            if entry["word_count_total"] == nil { entry["word_count_total"] = extraction.wordCount }
                        }
                    } else {
                        entry["markdown"] = extraction.markdown
                        entry["truncated"] = extraction.truncated
                    }
                    if let byline = extraction.byline { entry["byline"] = byline }
                    if let lang = extraction.lang { entry["lang"] = lang }
                } else if let message = extraction.message, !message.isEmpty {
                    entry["extract_error"] = message
                }
            } else {
                entry["extracted"] = false
                if Task.isCancelled { entry["extract_status"] = SearchExtractionStatus.cancelled.rawValue }
            }
            enriched.append(entry)
        }
        return enriched
    }
}
