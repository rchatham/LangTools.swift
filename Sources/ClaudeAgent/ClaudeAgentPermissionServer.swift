//
//  ClaudeAgentPermissionServer.swift
//  ClaudeAgent
//
//  A small MCP server, inside this process, that answers the CLI's permission prompts.
//  The CLI connects to it over HTTP on 127.0.0.1 and calls its one tool through
//  `--permission-prompt-tool`, the documented way for a program without an Agent SDK to
//  decide tool calls. Each call is passed to a `ClaudeAgentPermissionHandler`.
//
//  It speaks just enough of MCP's Streamable HTTP transport for that: `initialize`,
//  `ping`, `tools/list` and `tools/call`, each answered with one JSON response. It only
//  accepts requests that carry its random bearer token and a loopback Host header, so a web
//  page or another user's process can't use it.
//

#if os(macOS) || os(Linux)
import Foundation
import JSON
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

public final class ClaudeAgentPermissionServer: @unchecked Sendable {
    /// The server's name in the MCP config.
    public static let serverName = "langtools_permissions"
    /// The name of its one tool.
    public static let toolName = "approve"
    /// The value for `--permission-prompt-tool`.
    public static var promptToolName: String { "mcp__\(serverName)__\(toolName)" }

    /// The MCP protocol versions this server speaks, newest first.
    static let protocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    static let maximumHeaderBytes = 64 * 1024
    static let maximumBodyBytes = 16 * 1_048_576
    static let pollMilliseconds: Int32 = 200

    /// The port it listens on, on 127.0.0.1.
    public let port: UInt16
    /// The bearer token every request must carry.
    public let token: String
    public var url: URL { URL(string: "http://127.0.0.1:\(port)/mcp")! }

    private let listener: Int32
    private let handler: ClaudeAgentPermissionHandler
    private let lock = NSLock()
    private var _stopped = false
    private var stopped: Bool { lock.lock(); defer { lock.unlock() }; return _stopped }

    /// Starts listening on a free port on 127.0.0.1.
    public init(handler: @escaping ClaudeAgentPermissionHandler) throws {
        self.handler = handler
        self.token = Self.randomToken()
        #if canImport(Glibc)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif
        let descriptor = socket(AF_INET, streamType, 0)
        guard descriptor >= 0 else { throw ClaudeAgentError.permissionServerFailed("socket: \(Self.errnoText())") }

        var reuse: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(descriptor, 16) == 0 else {
            let reason = Self.errnoText()
            _ = Self.closeDescriptor(descriptor)
            throw ClaudeAgentError.permissionServerFailed("bind: \(reason)")
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard named == 0 else {
            let reason = Self.errnoText()
            _ = Self.closeDescriptor(descriptor)
            throw ClaudeAgentError.permissionServerFailed("getsockname: \(reason)")
        }
        self.listener = descriptor
        self.port = UInt16(bigEndian: address.sin_port)
        // A client that disconnects mid-write would otherwise raise SIGPIPE and end this process.
        _ = signal(SIGPIPE, SIG_IGN)
        Thread { [self] in acceptLoop() }.start()
    }

    deinit { stop() }

    /// Stops accepting connections. A permission prompt still waiting for its handler is
    /// denied, and the handler's task is cancelled.
    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        _stopped = true
    }

    /// An MCP config, for `--mcp-config`, that points the CLI at this server.
    public func mcpConfig() -> Data {
        let config: [String: Any] = [
            "mcpServers": [
                Self.serverName: [
                    "type": "http",
                    "url": url.absoluteString,
                    "headers": ["Authorization": "Bearer \(token)"],
                ] as [String: Any],
            ],
        ]
        return (try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    // MARK: - Connections

    private func acceptLoop() {
        defer { _ = Self.closeDescriptor(listener) }
        while !stopped {
            guard Self.waitForInput(listener) else { continue }
            let client = accept(listener, nil, nil)
            guard client >= 0 else {
                if errno == EINTR || errno == EAGAIN || errno == ECONNABORTED { continue }
                return
            }
            Thread { [self] in serve(client) }.start()
        }
    }

    private func serve(_ client: Int32) {
        defer { _ = Self.closeDescriptor(client) }
        var buffer = Data()
        while !stopped {
            guard let request = readRequest(client, buffer: &buffer) else { return }
            let response = respond(to: request)
            guard Self.writeAll(client, response.serialized()) else { return }
            if request.headers["connection"]?.lowercased() == "close" { return }
        }
    }

    private func readRequest(_ client: Int32, buffer: inout Data) -> HTTPRequest? {
        let separator = Data("\r\n\r\n".utf8)
        var found = buffer.range(of: separator)
        while found == nil {
            guard buffer.count <= Self.maximumHeaderBytes, read(client, into: &buffer) else { return nil }
            found = buffer.range(of: separator)
        }
        guard let headerEnd = found else { return nil }
        let headerText = String(decoding: buffer[buffer.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        var lines = headerText.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["transfer-encoding"] != nil { return nil }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0, length <= Self.maximumBodyBytes else { return nil }
        let bodyStart = headerEnd.upperBound
        while buffer.distance(from: bodyStart, to: buffer.endIndex) < length {
            guard read(client, into: &buffer) else { return nil }
        }
        let bodyEnd = buffer.index(bodyStart, offsetBy: length)
        let body = Data(buffer[bodyStart..<bodyEnd])
        buffer = Data(buffer[bodyEnd...])
        let target = String(requestLine[1])
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        return HTTPRequest(method: String(requestLine[0]), path: path, headers: headers, body: body)
    }

    /// Reads what's available into `buffer`. False when the peer closed or the server stopped.
    private func read(_ client: Int32, into buffer: inout Data) -> Bool {
        while !stopped {
            guard Self.waitForInput(client) else { continue }
            var chunk = [UInt8](repeating: 0, count: 16 * 1024)
            let count = recv(client, &chunk, chunk.count, 0)
            if count > 0 {
                buffer.append(contentsOf: chunk[0..<count])
                return true
            }
            if count < 0, errno == EINTR || errno == EAGAIN { continue }
            return false
        }
        return false
    }

    // MARK: - HTTP

    func respond(to request: HTTPRequest) -> HTTPResponse {
        guard request.path == "/mcp" else { return HTTPResponse(status: 404) }
        guard request.headers["origin"] == nil else { return HTTPResponse(status: 403) }
        let hosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
        guard let host = request.headers["host"], hosts.contains(host.lowercased()) else { return HTTPResponse(status: 403) }
        guard Self.constantTimeEqual(request.headers["authorization"] ?? "", "Bearer \(token)") else {
            return HTTPResponse(status: 401, headers: ["WWW-Authenticate": "Bearer"])
        }
        guard request.method == "POST" else { return HTTPResponse(status: 405, headers: ["Allow": "POST"]) }
        guard let message = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any] else {
            return .json(Self.errorMessage(id: NSNull(), code: -32700, message: "Parse error"), status: 400)
        }
        // A notification, or a response to a request this server never sends.
        guard let id = message["id"], let method = message["method"] as? String else { return HTTPResponse(status: 202) }
        let params = message["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            let version = Self.protocolVersions.contains(requested) ? requested : Self.protocolVersions[0]
            return .json(Self.resultMessage(id: id, result: [
                "protocolVersion": version,
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "langtools-permissions", "version": "1.0.0"],
            ] as [String: Any]))
        case "ping":
            return .json(Self.resultMessage(id: id, result: [String: Any]()))
        case "tools/list":
            return .json(Self.resultMessage(id: id, result: ["tools": [Self.toolDefinition]]))
        case "tools/call":
            guard params["name"] as? String == Self.toolName else {
                return .json(Self.errorMessage(id: id, code: -32602, message: "Unknown tool"))
            }
            let decision = decide(params["arguments"] as? [String: Any] ?? [:])
            return .json(Self.resultMessage(id: id, result: [
                "content": [["type": "text", "text": decision]],
                "isError": false,
            ] as [String: Any]))
        default:
            return .json(Self.errorMessage(id: id, code: -32601, message: "Method not found"))
        }
    }

    // MARK: - Decisions

    /// Asks the handler about one tool call and returns the JSON text the CLI expects.
    func decide(_ arguments: [String: Any]) -> String {
        let toolName = arguments["tool_name"] as? String ?? ""
        let inputObject = arguments["input"] ?? [String: Any]()
        let input = (try? JSONSerialization.data(withJSONObject: inputObject, options: [.fragmentsAllowed]))
            .flatMap { try? JSON(data: $0) } ?? .object([:])
        // The tool is listed to the agent like any MCP tool, but it only answers prompts.
        guard toolName != Self.promptToolName else {
            return Self.decisionText(.deny(message: "This tool only answers permission prompts."), originalInput: inputObject)
        }
        let request = ClaudeAgentPermissionRequest(toolName: toolName, input: input, toolUseID: arguments["tool_use_id"] as? String)

        let answer = DecisionBox()
        let answered = DispatchSemaphore(value: 0)
        let handler = self.handler
        let task = Task {
            answer.set(await handler(request))
            answered.signal()
        }
        while answered.wait(timeout: .now() + .milliseconds(Int(Self.pollMilliseconds))) == .timedOut {
            if stopped {
                task.cancel()
                return Self.decisionText(.deny(message: "The run ended before the app answered."), originalInput: inputObject)
            }
        }
        return Self.decisionText(answer.value ?? .deny(message: "The app gave no answer."), originalInput: inputObject)
    }

    /// `{"behavior":"allow","updatedInput":…}` or `{"behavior":"deny","message":…}`. An allow
    /// always carries `updatedInput`, the agent's own input when the app didn't change it,
    /// because some CLI versions need it.
    static func decisionText(_ decision: ClaudeAgentPermissionDecision, originalInput: Any) -> String {
        var object: [String: Any]
        switch decision {
        case .allow(let updatedInput):
            let input = updatedInput
                .flatMap { try? JSONEncoder().encode($0) }
                .flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) }
            object = ["behavior": "allow", "updatedInput": input ?? originalInput]
        case .deny(let message):
            object = ["behavior": "deny", "message": message]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return #"{"behavior":"deny","message":"The answer could not be encoded."}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    static let toolDefinition: [String: Any] = [
        "name": toolName,
        "description": "Answers permission prompts for the app that started this run.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "tool_name": ["type": "string"],
                "input": ["type": "object"],
                "tool_use_id": ["type": "string"],
            ],
            "required": ["tool_name", "input"],
        ] as [String: Any],
    ]

    // MARK: - Helpers

    static func resultMessage(id: Any, result: Any) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": result] }
    static func errorMessage(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message] as [String: Any]]
    }

    private static func randomToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8), b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// Waits up to `pollMilliseconds` for `descriptor` to be readable, so loops can notice `stop()`.
    private static func waitForInput(_ descriptor: Int32) -> Bool {
        var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        return poll(&poller, 1, pollMilliseconds) > 0
    }

    private static func writeAll(_ descriptor: Int32, _ data: Data) -> Bool {
        var offset = 0
        let bytes = [UInt8](data)
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, 0) }
            if written < 0, errno == EINTR { continue }
            guard written > 0 else { return false }
            offset += written
        }
        return true
    }

    private static func closeDescriptor(_ descriptor: Int32) -> Int32 {
        #if canImport(Glibc)
        return Glibc.close(descriptor)
        #else
        return Darwin.close(descriptor)
        #endif
    }

    private static func errnoText() -> String { String(cString: strerror(errno)) }
}

struct HTTPRequest {
    var method: String
    var path: String
    var headers: [String: String]
    var body: Data
}

struct HTTPResponse {
    var status: Int
    var headers: [String: String] = [:]
    var body = Data()

    static func json(_ object: [String: Any], status: Int = 200) -> HTTPResponse {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data()
        return HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: body)
    }

    func serialized() -> Data {
        let reasons = [200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed"]
        var head = "HTTP/1.1 \(status) \(reasons[status] ?? "Error")\r\n"
        var all = headers
        all["Content-Length"] = String(body.count)
        for (name, value) in all.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        return Data(head.utf8) + body
    }
}

private final class DecisionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: ClaudeAgentPermissionDecision?
    var value: ClaudeAgentPermissionDecision? { lock.lock(); defer { lock.unlock() }; return _value }
    func set(_ value: ClaudeAgentPermissionDecision) { lock.lock(); _value = value; lock.unlock() }
}
#endif
