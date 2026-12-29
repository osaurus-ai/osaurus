//
//  MCPCommand.swift
//  osaurus
//
//  Implements MCP (Model Context Protocol) stdio server that proxies tool calls to the local HTTP server.
//

import Foundation
import MCP

public struct MCPCommand: Command {
    public static let name = "mcp"

    public static func execute(args: [String]) async {
        if let sub = args.first, sub == "install" || sub == "uninstall" {
            await MCPInstall.execute(args: Array(args.dropFirst()), uninstall: sub == "uninstall")
            return
        }
        if args.contains("--help") || args.contains("-h") {
            printUsage()
            exit(EXIT_SUCCESS)
        }

        fputs("[MCP] Starting MCP command...\n", stderr)
        let workflowFilter = MCPWorkflowFilter.parse(args: args)
        // `--workflows` alone serves only workflows; add --tools to proxy
        // other tools beside them.
        let toolFilter = MCPToolFilter.parse(args: args) ?? (workflowFilter == nil ? nil : MCPToolFilter(patterns: ""))
        if let toolFilter {
            fputs("[MCP] Tool allow-list: \(toolFilter.summary)\n", stderr)
        }
        if let workflowFilter {
            fputs("[MCP] Workflows: \(workflowFilter.summary)\n", stderr)
        }
        let credential = resolvedAccessKey(args: args)

        // Ensure app server is up; auto-launch only if not already running
        let port = await ServerControl.ensureServerReadyOrExit()
        fputs("[MCP] Server ready on port \(port)\n", stderr)
        let baseURL = "http://127.0.0.1:\(port)"
        // The MCP host owns stdin/stdout and nobody watches stderr, so this
        // process never raises the approval prompt itself.
        let client = LocalServerClient(
            port: port, accessKey: credential, commandLabel: "mcp", interactive: false)
        if let credential {
            fputs("[MCP] Using access key from \(credential.source)\n", stderr)
        } else if client.hasToken {
            fputs("[MCP] Using this command-line tool's approval from Osaurus\n", stderr)
        } else if ProcessInfo.processInfo.environment[bridgeGrantEnvironmentKey] != nil {
            fputs("[MCP] Using the chat turn's agent grant from Osaurus\n", stderr)
        } else {
            fputs(
                "[MCP] No access key or approval: Osaurus will refuse the tools until you run "
                    + "`osaurus mcp install` in Terminal once\n", stderr)
        }
        let workflowTools = workflowFilter.map {
            MCPWorkflowTools(filter: $0, client: WorkflowClient(server: client), budget: callTimeout())
        }

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "cli"
        fputs("[MCP] Creating server with version: \(version)\n", stderr)

        // Build MCP server
        let server = MCP.Server(
            name: "Osaurus MCP Proxy",
            version: version,
            capabilities: .init(tools: .init(listChanged: false))
        )

        // Register ListTools -> GET /mcp/tools
        await server.withMethodHandler(MCP.ListTools.self) { _ in
            fputs("[MCP] Handling ListTools\n", stderr)
            var workflowList: [MCP.Tool] = []
            if let workflowTools {
                do {
                    workflowList = try await workflowTools.tools()
                } catch let error as WorkflowClientError {
                    throw MCPError.internalError("Failed to list workflows: \(error.message)")
                } catch {
                    throw MCPError.internalError("Failed to list workflows: \(error.localizedDescription)")
                }
                fputs("[MCP] Workflow tools: \(workflowList.count - 1)\n", stderr)
            }
            if toolFilter?.admitsNothing == true { return .init(tools: workflowList) }
            let workflowNames = Set(workflowList.map(\.name))
            guard let url = URL(string: "\(baseURL)/mcp/tools") else {
                throw MCPError.internalError("Invalid tools URL")
            }
            fputs("[MCP] Fetching tools from \(url)\n", stderr)
            let request = makeProxyRequest(url: url, method: "GET", timeout: 5.0, credential: credential)
            do {
                let (data, http) = try await client.data(for: request)
                if http.statusCode == 401 {
                    throw MCPError.internalError("Failed to list tools: \(client.unauthorizedHint)")
                }
                guard http.statusCode == 200 else {
                    let body = String(bytes: data, encoding: .utf8) ?? ""
                    throw MCPError.internalError(
                        "Failed to list tools: HTTP \(http.statusCode)\(body.isEmpty ? "" : ": \(body)")"
                    )
                }
                fputs("[MCP] Tools fetched successfully\n", stderr)
                let tools: [MCP.Tool]
                if let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let arr = obj["tools"] as? [[String: Any]]
                {
                    tools = arr.map { item in
                        let name = (item["name"] as? String) ?? ""
                        let description = (item["description"] as? String) ?? ""
                        let schemaAny = item["inputSchema"]
                        let schema = toMCPValue(from: schemaAny)
                        return MCP.Tool(name: name, description: description, inputSchema: schema)
                    }
                } else {
                    throw MCPError.internalError("Failed to list tools: unexpected response shape")
                }
                let proxied = tools.filter { !workflowNames.contains($0.name) }
                guard let toolFilter else { return .init(tools: proxied + workflowList) }
                let admitted = proxied.filter { toolFilter.admits($0.name) }
                fputs("[MCP] Tools: \(admitted.count) of \(tools.count) after allow-list\n", stderr)
                return .init(tools: admitted + workflowList)
            } catch let error as MCPError {
                throw error
            } catch {
                fputs("[MCP] Error fetching tools: \(error)\n", stderr)
                throw MCPError.internalError("Failed to list tools: \(error.localizedDescription)")
            }
        }

        // Register CallTool -> POST /mcp/call
        await server.withMethodHandler(MCP.CallTool.self) { params in
            fputs("[MCP] Handling CallTool: \(params.name)\n", stderr)
            if let workflowTools,
                let result = await workflowTools.call(params.name, arguments: MCPWorkflowTools.plain(params.arguments))
            {
                return result
            }
            // Enforce the allow-list here too. `ListTools` only controls what a
            // well-behaved client is *shown*; nothing stops it calling a name it
            // learned elsewhere, and the excluded set includes dispatch tools.
            if let toolFilter, !toolFilter.admits(params.name) {
                fputs("[MCP] Refused \(params.name): not in allow-list\n", stderr)
                throw MCPError.invalidParams("Tool '\(params.name)' is not available on this server")
            }
            struct CallBody: Encodable {
                let name: String
                let arguments: MCP.Value?
            }
            struct CallResponse: Decodable {
                struct Item: Decodable {
                    let type: String
                    let text: String?
                }
                let content: [Item]
                let isError: Bool
            }
            guard let url = URL(string: "\(baseURL)/mcp/call") else {
                return .init(content: [.text(text: "Invalid URL", annotations: nil, _meta: nil)], isError: true)
            }
            var request = makeProxyRequest(url: url, method: "POST", timeout: callTimeout(), credential: credential)
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            if let toolCallId = toolCallId(from: params._meta) {
                request.setValue(toolCallId, forHTTPHeaderField: toolCallIdHeaderName)
            }

            do {
                // Wrap dictionary arguments into a single MCP.Value object if present
                let argValue: MCP.Value? = params.arguments.map { .object($0) }
                let body = CallBody(name: params.name, arguments: argValue)
                request.httpBody = try JSONEncoder().encode(body)

                let (data, http) = try await client.data(for: request)
                if http.statusCode == 401 {
                    return .init(
                        content: [.text(text: client.unauthorizedHint, annotations: nil, _meta: nil)],
                        isError: true
                    )
                }
                guard http.statusCode == 200 else {
                    let message = String(bytes: data, encoding: .utf8) ?? ""
                    return .init(
                        content: [.text(text: "HTTP \(http.statusCode): \(message)", annotations: nil, _meta: nil)],
                        isError: true
                    )
                }
                let decoded = try JSONDecoder().decode(CallResponse.self, from: data)
                // Aggregate text items into a single text content to match our server's MCP usage
                let text = decoded.content.compactMap { $0.type == "text" ? $0.text : nil }.joined()
                if text.isEmpty {
                    return .init(content: [], isError: decoded.isError)
                } else {
                    return .init(content: [.text(text: text, annotations: nil, _meta: nil)], isError: decoded.isError)
                }
            } catch {
                fputs("[MCP] Error calling tool: \(error)\n", stderr)
                return .init(
                    content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)],
                    isError: true
                )
            }
        }

        // Start stdio transport
        do {
            fputs("[MCP] Starting Stdio transport...\n", stderr)
            let transport = MCP.StdioTransport()
            try await server.start(transport: transport)
            fputs("[MCP] Server started.\n", stderr)

            // MCP hosts stop a stdio server by closing its stdin; a process
            // that outlives that is left behind as an orphan.
            await server.waitUntilCompleted()
            exit(EXIT_SUCCESS)
        } catch {
            fputs("MCP server error: \(error.localizedDescription)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    static func resolvedAccessKey(
        args: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AccessKeyCredential? {
        AccessKeyResolver.resolve(args: args, environment: environment)
    }

    static let callTimeoutEnvironmentKey = "OSAURUS_MCP_CALL_TIMEOUT"

    /// Seconds a `tools/call` may take. A tool like `workflow_test` runs a
    /// whole workflow and sends nothing until it ends, so the request's idle
    /// timeout is the call's budget.
    static func callTimeout(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval {
        if let raw = environment[callTimeoutEnvironmentKey], let seconds = TimeInterval(raw), seconds > 0 {
            return seconds
        }
        return 15 * 60
    }

    static func makeProxyRequest(
        url: URL,
        method: String,
        timeout: TimeInterval,
        credential: AccessKeyCredential?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = timeout
        if let credential {
            request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
        }
        // Present the per-turn bridge grant when Osaurus spawned us for one of
        // its own chat turns. It tells the server which agent's tool call this
        // is — identity the process boundary would otherwise drop, since the
        // server sees an ordinary loopback request either way. Absent for a
        // user-configured MCP client, which is exactly the caller that should
        // not be able to act as an agent.
        if let grant = environment[bridgeGrantEnvironmentKey],
            !grant.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            request.setValue(grant, forHTTPHeaderField: bridgeGrantHeaderName)
        }
        return request
    }

    /// Kept in sync with `HarnessGrantStore` in OsaurusCore. The CLI
    /// does not depend on Core, so the two constants are duplicated rather than
    /// shared; `MCPBridgeGrantTests` pins the literals on both sides.
    static let bridgeGrantEnvironmentKey = "OSAURUS_MCP_BRIDGE_GRANT"
    static let bridgeGrantHeaderName = "X-Osaurus-Bridge-Grant"
    /// `HarnessBridgeCall.toolCallIdHeader` / `claudeToolUseIdMetaKey` in
    /// OsaurusCore, pinned the same way.
    static let toolCallIdHeaderName = "X-Osaurus-Tool-Call-Id"
    static let claudeToolUseIdMetaKey = "claudecode/toolUseId"

    /// The client's id for this call, when it sends one in `_meta` (Claude
    /// Code does), so the app can tie the call to the chat row showing it.
    static func toolCallId(from meta: MCP.Metadata?) -> String? {
        guard let id = meta?[claudeToolUseIdMetaKey]?.stringValue?.trimmingCharacters(in: .whitespaces),
            !id.isEmpty
        else { return nil }
        return id
    }

    private static func printUsage() {
        let usage = """
            Usage:
              osaurus mcp [--access-key KEY] [--tools PATTERNS] [--workflows [PATTERNS]]
              osaurus mcp install --client NAME [--tools PATTERNS] [--workflows [PATTERNS]] [--print] [--force]
              osaurus mcp uninstall --client NAME [--print]

            Runs an MCP stdio server that proxies tool discovery and calls to
            the local Osaurus HTTP server. The MCP routes need a key, so
            approve this command-line tool once: run `osaurus mcp install` or
            `osaurus agent list` in Terminal and click Allow in Osaurus. Scripts can
            pass --access-key or OSAURUS_MCP_ACCESS_KEY instead.

            --tools limits which tools are exposed. Comma-separated names, each
            optionally ending in '*' to match by prefix. Omitted, every tool is
            proxied — which is well over a hundred definitions, so
            clients with a narrow purpose should scope this down:

              osaurus mcp --tools "osaurus_inspect,osaurus_help"
              osaurus mcp --tools "osaurus_*"

            Excluded tools are hidden from tools/list and refused on call.

            --workflows serves your installed workflows as tools (workflow_<name>),
            plus workflow_run_status. Alone it serves every workflow; or give
            comma-separated names, ids or tool names ('*' suffix matches by prefix).
            With --workflows and no --tools, only workflow tools are served.
            Starting a workflow needs this command-line tool approved, even when
            Osaurus is not exposed to the network. A run that stops for a form
            returns status awaiting_user and its run_id; answer the form in
            Osaurus, then call workflow_run_status.

              osaurus mcp --workflows
              osaurus mcp --workflows "daily_brief,invoice*"

            install adds this server to an MCP client's config (cursor,
            claude-code, claude-desktop, codex) and asks Osaurus to approve it.
            See `osaurus mcp install --help`.

            Accepted environment variables:
              OSAURUS_MCP_ACCESS_KEY, OSAURUS_ACCESS_KEY, OSAURUS_API_KEY,
              OSU_ACCESS_KEY, OSU_API_KEY, OSAURUS_MCP_AUTHORIZATION,
              HTTP_AUTHORIZATION, AUTHORIZATION
            """
        print(usage)
    }

    // Convert loosely-typed JSON (from JSONSerialization) into MCP.Value
    static func toMCPValue(from any: Any?) -> MCP.Value {
        guard let value = any else { return .null }
        if value is NSNull { return .null }
        // JSONSerialization decodes every JSON number AND boolean as NSNumber, so
        // this branch must run before any `as? Bool` / `as? Int` cast: in
        // Foundation's bridging both `NSNumber(value: 0) as? Bool` and
        // `NSNumber(value: 1) as? Bool` succeed, so a plain JSON integer 0 or 1
        // would otherwise be miscast to a boolean and corrupt the proxied tool
        // schema (e.g. {"minimum": 0} -> {"minimum": false}). Use the CFBoolean
        // type id to tell a real JSON boolean apart from the integers 0/1.
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            return .double(n.doubleValue)
        }
        if let s = value as? String { return .string(s) }
        if let arr = value as? [Any] {
            return .array(arr.map { toMCPValue(from: $0) })
        }
        if let dict = value as? [String: Any] {
            var mapped: [String: MCP.Value] = [:]
            for (k, v) in dict {
                mapped[k] = toMCPValue(from: v)
            }
            return .object(mapped)
        }
        return .null
    }
}
