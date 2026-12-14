//
//  ClaudeAgentBackendTests.swift
//  AgentRuntimeTests
//
//  Runs specs on the claude-agent backend against a shell script that stands in for the CLI.
//

import XCTest
@testable import AgentRuntime
@testable import AgentRuntimeProviders
import Agents
import ClaudeAgent
import LangTools

#if os(macOS) || os(Linux)
final class ClaudeAgentBackendTests: XCTestCase {
    private var directory: URL!
    private let anthropic = LangToolsProviderID(rawValue: "anthropic")

    private static let initLine = #"{"type":"system","subtype":"init","session_id":"6b2d0c1e-0000-4000-8000-000000000001","cwd":"/tmp/work","tools":["Read","Bash"],"mcp_servers":[],"model":"claude-sonnet-4-6","permissionMode":"default","apiKeySource":"ANTHROPIC_API_KEY","claude_code_version":"2.1.0"}"#
    private static let toolUseLine = #"{"type":"assistant","session_id":"6b2d0c1e-0000-4000-8000-000000000001","parent_tool_use_id":null,"message":{"role":"assistant","model":"claude-sonnet-4-6","content":[{"type":"text","text":"Let me look."},{"type":"tool_use","id":"toolu_1","name":"Read","input":{"file_path":"README.md"}}],"stop_reason":"tool_use"}}"#
    private static let toolResultLine = #"{"type":"user","session_id":"6b2d0c1e-0000-4000-8000-000000000001","parent_tool_use_id":null,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"Hello","is_error":false}]}}"#
    private static let failedToolLine = #"{"type":"user","session_id":"6b2d0c1e-0000-4000-8000-000000000001","parent_tool_use_id":null,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"File not found","is_error":true}]}}"#
    private static let successLine = #"{"type":"result","subtype":"success","session_id":"6b2d0c1e-0000-4000-8000-000000000001","is_error":false,"num_turns":2,"result":"The README says hello.","structured_output":{"answer":"hello"}}"#
    private static let maxTurnsLine = #"{"type":"result","subtype":"error_max_turns","session_id":"6b2d0c1e-0000-4000-8000-000000000001","is_error":true,"num_turns":1,"errors":["Reached maximum number of turns (1)"]}"#

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-agent-backend-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Installs a `claude` script that records its input and prints `lines`, and returns a
    /// backend whose PATH finds it.
    private func backend(lines: [String], environment extra: [String: String] = ["ANTHROPIC_API_KEY": "sk-test"], options: ClaudeAgentOptions = ClaudeAgentOptions()) throws -> ClaudeAgentBackend {
        try (lines.joined(separator: "\n") + "\n").write(to: directory.appendingPathComponent("fixture.ndjson"), atomically: true, encoding: .utf8)
        let script = directory.appendingPathComponent("claude")
        try """
        #!/bin/sh
        DIR="$(dirname "$0")"
        cat > "$DIR/stdin.txt"
        printf '%s\\n' "$@" > "$DIR/args.txt"
        env > "$DIR/env.txt"
        cat "$DIR/fixture.ndjson"

        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: script.path)
        var environment = ["PATH": directory.path + ":/usr/bin:/bin"]
        environment.merge(extra) { $1 }
        return ClaudeAgentBackend(environment: environment, workingDirectory: directory, options: options)
    }

    private func read(_ name: String) throws -> String {
        try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
    }

    private func spec(tools: [String] = ["Read"], messages: [AgentSpec.Message] = [.user("Summarize the README.")], responseSchema: JSONSchema? = nil) -> AgentSpec {
        AgentSpec(name: "Reader", instructions: "Answer in one sentence.", provider: anthropic, model: "claude-sonnet-4-6", backend: ClaudeAgentBackend.id, messages: messages, tools: tools, responseSchema: responseSchema)
    }

    private func runner(_ backend: ClaudeAgentBackend) -> AgentRunner {
        AgentRunner(providers: .builtIn, credentials: .keys([:]), backends: [backend])
    }

    // MARK: - Running through AgentRunner

    func testRunsASpecAndReportsAgentEvents() async throws {
        let backend = try backend(lines: [Self.initLine, Self.toolUseLine, Self.toolResultLine, Self.successLine])
        let result = await runner(backend).run(spec())

        XCTAssertEqual(result.status, .completed, result.error ?? "")
        XCTAssertEqual(result.output, "The README says hello.")
        XCTAssertEqual(result.events.map(\.kind), [.started, .toolCalled, .toolCompleted, .completed])
        XCTAssertEqual(result.events[0].detail, "Summarize the README.")
        XCTAssertEqual(result.events[1].tool, "Read")
        XCTAssertEqual(result.events[1].detail, #"{"file_path":"README.md"}"#)
        XCTAssertEqual(result.events[2].detail, "Hello")

        XCTAssertEqual(try read("stdin.txt"), "Summarize the README.")
        let args = try read("args.txt").split(separator: "\n").map(String.init)
        XCTAssertEqual(args, try backend.runOptions(for: spec()).arguments)
        XCTAssertTrue(args.contains("--bare"))
        XCTAssertEqual(args.firstIndex(of: "--model").map { args[$0 + 1] }, "claude-sonnet-4-6")
        XCTAssertEqual(args.firstIndex(of: "--allowedTools").map { args[$0 + 1] }, "Read")
        XCTAssertEqual(args.firstIndex(of: "--append-system-prompt").map { args[$0 + 1] }, "Answer in one sentence.")
        XCTAssertTrue(try read("env.txt").contains("ANTHROPIC_API_KEY=sk-test"))
    }

    func testStructuredOutputIsTheAnswerWhenTheSpecHasASchema() async throws {
        let schema = JSONSchema.object(properties: ["answer": .string()], required: ["answer"])
        let backend = try backend(lines: [Self.initLine, Self.successLine])
        let result = await runner(backend).run(spec(responseSchema: schema))

        XCTAssertEqual(result.output, #"{"answer":"hello"}"#)
        let args = try read("args.txt").split(separator: "\n").map(String.init)
        XCTAssertNotNil(args.firstIndex(of: "--json-schema"))
    }

    func testFailedToolIsAnErrorEvent() async throws {
        let backend = try backend(lines: [Self.initLine, Self.toolUseLine, Self.failedToolLine, Self.successLine])
        let result = await runner(backend).run(spec())
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.events.map(\.kind), [.started, .toolCalled, .error, .completed])
        XCTAssertEqual(result.events[2].detail, "File not found")
    }

    func testErrorResultFailsTheRun() async throws {
        let backend = try backend(lines: [Self.initLine, Self.maxTurnsLine])
        let result = await runner(backend).run(spec())
        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.error, "Reached maximum number of turns (1)")
        XCTAssertEqual(result.events.last?.kind, .completed)
        XCTAssertEqual(result.events.last?.isError, true)
    }

    // MARK: - Mapping the spec

    func testConversationAndSystemMessagesMapOntoTheRun() throws {
        let backend = ClaudeAgentBackend(environment: [:], options: ClaudeAgentOptions(allowedTools: ["Bash"], appendSystemPrompt: "Host rules."))
        let spec = spec(tools: ["Read", "Bash"], messages: [.system("Be terse."), .user("What's in it?"), .assistant("A README."), .user("Summarize it.")])
        let options = try backend.runOptions(for: spec)

        XCTAssertEqual(options.model, "claude-sonnet-4-6")
        XCTAssertEqual(options.allowedTools, ["Bash", "Read"])
        XCTAssertEqual(options.appendSystemPrompt, "Host rules.\n\nAnswer in one sentence.\n\nBe terse.")
        XCTAssertEqual(ClaudeAgentBackend.prompt(for: spec), "User: What's in it?\n\nAssistant: A README.\n\nUser: Summarize it.")
        XCTAssertEqual(ClaudeAgentBackend.prompt(for: self.spec()), "Summarize the README.")
    }

    // MARK: - Validation

    func testValidationNeedsAnthropicNoDelegatesTheCLIAndAKey() throws {
        let backend = try backend(lines: [Self.successLine])
        XCTAssertNoThrow(try runner(backend).validate(spec()))

        var openAI = spec()
        openAI.provider = LangToolsProviderID(rawValue: "openai")
        XCTAssertThrowsError(try runner(backend).validate(openAI))

        var withDelegate = spec()
        withDelegate.delegates = [AgentSpec(name: "Helper", instructions: "x", provider: anthropic, model: "claude-sonnet-4-6", messages: [])]
        XCTAssertThrowsError(try runner(backend).validate(withDelegate))

        let noKey = try self.backend(lines: [Self.successLine], environment: [:])
        XCTAssertThrowsError(try runner(noKey).validate(spec())) { error in
            XCTAssertEqual(error as? AgentRuntimeError, .missingCredential(provider: "anthropic", environmentVariable: "ANTHROPIC_API_KEY"))
        }
        let bedrock = try self.backend(lines: [Self.successLine], environment: ["CLAUDE_CODE_USE_BEDROCK": "1"])
        XCTAssertNoThrow(try runner(bedrock).validate(spec()))

        let noCLI = ClaudeAgentBackend(environment: ["PATH": directory.appendingPathComponent("missing").path, "ANTHROPIC_API_KEY": "sk-test"])
        XCTAssertThrowsError(try runner(noCLI).validate(spec())) { error in
            XCTAssertEqual(error as? ClaudeAgentError, .executableNotFound)
        }
    }

    func testBuiltInBackendsIncludeClaudeAgent() {
        let ids: [AgentBackendID] = [any AgentBackend].builtIn.map(\.id)
        XCTAssertEqual(ids, [ClaudeAgentBackend.id])
        XCTAssertTrue(AgentRunner(providers: .builtIn, backends: .builtIn).availableBackends.contains("claude-agent"))
    }
}
#endif
