//
//  ClaudeAgentPermissionServerTests.swift
//  ClaudeAgentTests
//
//  Talks to the permission server over HTTP the way the CLI's MCP client does.
//

import XCTest
import JSON
@testable import ClaudeAgent
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if os(macOS) || os(Linux)
final class ClaudeAgentPermissionServerTests: XCTestCase {
    private var server: ClaudeAgentPermissionServer!
    private let requests = RequestLog()

    override func setUpWithError() throws {
        let log = requests
        server = try ClaudeAgentPermissionServer { request in
            log.append(request)
            switch request.toolName {
            case "Bash": return .deny(message: "No shell commands.")
            case "Write": return .allow(updatedInput: .object(["file_path": .string("/tmp/safe.txt"), "content": .string("hi")]))
            default: return .allow
            }
        }
    }

    override func tearDown() {
        server.stop()
    }

    private func post(_ body: [String: Any], headers: [String: String]? = nil) async throws -> (status: Int, json: [String: Any]?) {
        var request = URLRequest(url: server.url)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        for (name, value) in headers ?? ["Authorization": "Bearer \(server.token)"] { request.setValue(value, forHTTPHeaderField: name) }
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> (status: Int, json: [String: Any]?) {
        try await withCheckedThrowingContinuation { continuation in
            URLSession.shared.dataTask(with: request) { data, response, error in
                if let error { return continuation.resume(throwing: error) }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
                continuation.resume(returning: (status, json))
            }.resume()
        }
    }

    private func call(_ arguments: [String: Any]) async throws -> [String: Any] {
        let (status, json) = try await post(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "approve", "arguments": arguments] as [String: Any]])
        XCTAssertEqual(status, 200)
        let result = try XCTUnwrap(json?["result"] as? [String: Any])
        XCTAssertNil(result["structuredContent"])
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        XCTAssertEqual(content.count, 1)
        XCTAssertEqual(content.first?["type"] as? String, "text")
        let text = try XCTUnwrap(content.first?["text"] as? String)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    func testInitializeAndListTheTool() async throws {
        let (status, json) = try await post(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-03-26", "capabilities": [String: Any](), "clientInfo": ["name": "test", "version": "1"]] as [String: Any]])
        XCTAssertEqual(status, 200)
        let result = try XCTUnwrap(json?["result"] as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? String, "2025-03-26")
        XCTAssertNotNil((result["capabilities"] as? [String: Any])?["tools"])
        XCTAssertEqual(json?["id"] as? Int, 1)

        let (unknownStatus, unknownJSON) = try await post(["jsonrpc": "2.0", "id": "a", "method": "initialize", "params": ["protocolVersion": "1999-01-01"]])
        XCTAssertEqual(unknownStatus, 200)
        XCTAssertEqual((unknownJSON?["result"] as? [String: Any])?["protocolVersion"] as? String, ClaudeAgentPermissionServer.protocolVersions[0])
        XCTAssertEqual(unknownJSON?["id"] as? String, "a")

        let (notified, _) = try await post(["jsonrpc": "2.0", "method": "notifications/initialized"])
        XCTAssertEqual(notified, 202)

        let (listed, list) = try await post(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        XCTAssertEqual(listed, 200)
        let tools = try XCTUnwrap((list?["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.map { $0["name"] as? String }, ["approve"])
        XCTAssertNil(tools.first?["outputSchema"])
    }

    func testAllowKeepsTheAgentsInput() async throws {
        let answer = try await call(["tool_name": "Read", "input": ["file_path": "/tmp/a.txt"], "tool_use_id": "toolu_9"])
        XCTAssertEqual(answer["behavior"] as? String, "allow")
        XCTAssertEqual((answer["updatedInput"] as? [String: Any])?["file_path"] as? String, "/tmp/a.txt")
        XCTAssertEqual(requests.all, [ClaudeAgentPermissionRequest(toolName: "Read", input: .object(["file_path": .string("/tmp/a.txt")]), toolUseID: "toolu_9")])
    }

    func testAllowWithChangedInputAndDeny() async throws {
        let changed = try await call(["tool_name": "Write", "input": ["file_path": "/etc/hosts", "content": "hi"]])
        XCTAssertEqual(changed["behavior"] as? String, "allow")
        XCTAssertEqual((changed["updatedInput"] as? [String: Any])?["file_path"] as? String, "/tmp/safe.txt")

        let denied = try await call(["tool_name": "Bash", "input": ["command": "rm -rf build"]])
        XCTAssertEqual(denied["behavior"] as? String, "deny")
        XCTAssertEqual(denied["message"] as? String, "No shell commands.")
    }

    func testTheAgentCannotApproveItselfThroughTheTool() async throws {
        let answer = try await call(["tool_name": ClaudeAgentPermissionServer.promptToolName, "input": ["tool_name": "Bash"]])
        XCTAssertEqual(answer["behavior"] as? String, "deny")
        XCTAssertTrue(requests.all.isEmpty)
    }

    func testRejectsRequestsWithoutTheTokenOrFromABrowser() async throws {
        let ping: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "ping"]
        let (noToken, _) = try await post(ping, headers: [:])
        XCTAssertEqual(noToken, 401)
        let (wrongToken, _) = try await post(ping, headers: ["Authorization": "Bearer nope"])
        XCTAssertEqual(wrongToken, 401)
        let (fromPage, _) = try await post(ping, headers: ["Authorization": "Bearer \(server.token)", "Origin": "https://example.com"])
        XCTAssertEqual(fromPage, 403)
        let (ok, _) = try await post(ping)
        XCTAssertEqual(ok, 200)

        var get = URLRequest(url: server.url)
        get.setValue("Bearer \(server.token)", forHTTPHeaderField: "Authorization")
        let (getStatus, _) = try await send(get)
        XCTAssertEqual(getStatus, 405)
    }

    func testMCPConfigPointsAtTheServer() throws {
        let config = try XCTUnwrap(try JSONSerialization.jsonObject(with: server.mcpConfig()) as? [String: Any])
        let entry = try XCTUnwrap((config["mcpServers"] as? [String: Any])?[ClaudeAgentPermissionServer.serverName] as? [String: Any])
        XCTAssertEqual(entry["type"] as? String, "http")
        XCTAssertEqual(entry["url"] as? String, "http://127.0.0.1:\(server.port)/mcp")
        XCTAssertEqual((entry["headers"] as? [String: String])?["Authorization"], "Bearer \(server.token)")
        XCTAssertEqual(ClaudeAgentPermissionServer.promptToolName, "mcp__langtools_permissions__approve")
    }

    func testStoppingDeniesAPromptStillWaiting() throws {
        let waiting = try ClaudeAgentPermissionServer { _ in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            return .allow
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { waiting.stop() }
        let text = waiting.decide(["tool_name": "Bash", "input": ["command": "ls"]])
        let answer = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(answer["behavior"] as? String, "deny")
    }
}

private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [ClaudeAgentPermissionRequest] = []
    var all: [ClaudeAgentPermissionRequest] { lock.lock(); defer { lock.unlock() }; return requests }
    func append(_ request: ClaudeAgentPermissionRequest) { lock.lock(); requests.append(request); lock.unlock() }
}
#endif
