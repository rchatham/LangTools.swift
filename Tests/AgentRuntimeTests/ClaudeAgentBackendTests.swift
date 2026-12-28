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
import TestUtils

#if os(macOS) || os(Linux)
final class ClaudeAgentBackendTests: XCTestCase {
    private var directory: URL!
    private let anthropic = LangToolsProviderID(rawValue: "anthropic")

    private typealias Line = ClaudeAgentFixtures

    override func setUpWithError() throws {
        directory = try FakeClaudeCLI.makeDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Installs a `claude` script that records its input and prints `lines`, and returns a
    /// backend whose PATH finds it.
    private func backend(lines: [String], environment extra: [String: String] = ["ANTHROPIC_API_KEY": "sk-test"], options: ClaudeAgentOptions = ClaudeAgentOptions()) throws -> ClaudeAgentBackend {
        try FakeClaudeCLI.install(in: directory, fixture: lines.joined(separator: "\n") + "\n")
        var environment = ["PATH": directory.path + ":/usr/bin:/bin"]
        environment.merge(extra) { $1 }
        return ClaudeAgentBackend(environment: environment, workingDirectory: directory, options: options)
    }

    private func read(_ name: String) throws -> String {
        try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
    }

    private func spec(tools: [String] = ["Read"], messages: [AgentSpec.Message] = [.user("Summarize the README.")], responseSchema: JSONSchema? = nil) -> AgentSpec {
        AgentSpec(name: "Reader", instructions: "Answer in one sentence.", provider: anthropic, model: "claude-sonnet-4-6", backend: .claudeAgent, messages: messages, tools: tools, responseSchema: responseSchema)
    }

    private func runner(_ backend: ClaudeAgentBackend, credentials: AgentCredentials = .keys([:])) -> AgentRunner {
        AgentRunner(providers: .builtIn, credentials: credentials, backends: AgentBackendRegistry([backend]))
    }

    // MARK: - Running through AgentRunner

    func testRunsASpecAndReportsAgentEvents() async throws {
        let backend = try backend(lines: [Line.initLine, Line.assistantToolUseLine, Line.toolResultLine, Line.successLine])
        let result = await runner(backend).run(spec())

        XCTAssertEqual(result.status, .completed, result.error ?? "")
        XCTAssertEqual(result.output, "The README says hello.")
        XCTAssertEqual(result.events.map(\.kind), [.started, .toolCalled, .toolCompleted, .completed])
        XCTAssertEqual(result.events[0].detail, "Summarize the README.")
        XCTAssertEqual(result.events[1].tool, "Read")
        XCTAssertEqual(result.events[1].detail, #"{"file_path":"/tmp/work/README.md"}"#)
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
        let backend = try backend(lines: [Line.initLine, Line.successLine])
        let result = await runner(backend).run(spec(responseSchema: schema))

        XCTAssertEqual(result.output, #"{"answer":"hello"}"#)
        let args = try read("args.txt").split(separator: "\n").map(String.init)
        let schemaArgument = try XCTUnwrap(args.firstIndex(of: "--json-schema").map { args[$0 + 1] })
        XCTAssertEqual(try JSON(data: Data(schemaArgument.utf8)), try JSON(data: JSONEncoder().encode(schema)))
    }

    func testFailedToolIsAnErrorEvent() async throws {
        let backend = try backend(lines: [Line.initLine, Line.assistantToolUseLine, Line.failedToolResultLine, Line.successLine])
        let result = await runner(backend).run(spec())
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.events.map(\.kind), [.started, .toolCalled, .error, .completed])
        XCTAssertEqual(result.events[2].detail, "File not found")
    }

    func testErrorResultFailsTheRun() async throws {
        let backend = try backend(lines: [Line.initLine, Line.maxTurnsLine])
        let result = await runner(backend).run(spec())
        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.error, "Reached maximum number of turns (1)")
        XCTAssertEqual(result.events.last?.detail, "Reached maximum number of turns (1)")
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
        let backend = try backend(lines: [Line.successLine])
        XCTAssertNoThrow(try runner(backend).validate(spec()))

        var openAI = spec()
        openAI.provider = LangToolsProviderID(rawValue: "openai")
        XCTAssertThrowsError(try runner(backend).validate(openAI))

        var withDelegate = spec()
        withDelegate.delegates = [AgentSpec(name: "Helper", instructions: "x", provider: anthropic, model: "claude-sonnet-4-6", messages: [])]
        XCTAssertThrowsError(try runner(backend).validate(withDelegate))

        let noKey = try self.backend(lines: [Line.successLine], environment: [:])
        XCTAssertThrowsError(try runner(noKey).validate(spec())) { error in
            XCTAssertEqual(error as? AgentRuntimeError, .missingCredential(provider: "anthropic", environmentVariable: "ANTHROPIC_API_KEY"))
        }
        let bedrock = try self.backend(lines: [Line.successLine], environment: ["CLAUDE_CODE_USE_BEDROCK": "1"])
        XCTAssertNoThrow(try runner(bedrock).validate(spec()))
        let foundry = try self.backend(lines: [Line.successLine], environment: ["CLAUDE_CODE_USE_FOUNDRY": "1"])
        XCTAssertNoThrow(try runner(foundry).validate(spec()))

        let noCLI = ClaudeAgentBackend(environment: ["PATH": directory.appendingPathComponent("missing").path, "ANTHROPIC_API_KEY": "sk-test"])
        XCTAssertThrowsError(try runner(noCLI).validate(spec())) { error in
            XCTAssertEqual(error as? ClaudeAgentError, .executableNotFound)
        }
    }

    func testUsesTheRunnersAnthropicKey() async throws {
        let backend = try backend(lines: [Line.initLine, Line.successLine], environment: [:])
        let runner = runner(backend, credentials: .keys([anthropic: "sk-runner"]))
        XCTAssertNoThrow(try runner.validate(spec()))

        let result = await runner.run(spec())
        XCTAssertEqual(result.status, .completed, result.error ?? "")
        XCTAssertTrue(try read("env.txt").contains("ANTHROPIC_API_KEY=sk-runner"))
    }

    func testRunWithoutAResultFails() async throws {
        let backend = try backend(lines: [Line.initLine])
        let result = await runner(backend).run(spec())
        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.error, ClaudeAgentError.processFailed(status: 0, stderr: "").errorDescription)
    }

    func testPermissionHandlerReachesTheCLI() async throws {
        var backend = try backend(lines: [Line.initLine, Line.successLine])
        backend.permissionHandler = { _ in .deny(message: "No.") }
        let result = await runner(backend).run(spec())
        XCTAssertEqual(result.status, .completed, result.error ?? "")
        let args = try read("args.txt").split(separator: "\n").map(String.init)
        XCTAssertEqual(Array(args.suffix(2)), ["--permission-prompt-tool", ClaudeAgentPermissionServer.promptToolName])
        XCTAssertTrue(args.contains("--mcp-config"))
    }

    func testBuiltInBackendsIncludeClaudeAgent() {
        XCTAssertEqual(AgentBackendRegistry.builtIn.ids, [.claudeAgent, .langTools])
        XCTAssertNotNil(AgentBackendRegistry.builtIn.backend(for: "claude-agent"))
    }
}
#endif
