//
//  AgentBackendTests.swift
//  AgentRuntimeTests
//

import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import AgentRuntime
import AgentRuntimeProviders
import Agents
import LangTools

/// A backend that runs its own loop, as an outside agent would: it reports a tool call and
/// answers with the spec's last message, without touching the spec's provider.
private struct EchoBackend: AgentBackend {
    var id: AgentBackendID = "echo"
    var validationError: Error?
    var runError: Error?
    var delay: Double = 0
    let calls = CallLog()

    func validate(_ spec: AgentSpec, context: AgentBackendContext) throws {
        calls.append("validate:\(spec.name)")
        if let validationError { throw validationError }
    }

    func run(_ spec: AgentSpec, context: AgentBackendContext, eventHandler: @escaping (AgentEvent) -> Void) async throws -> String {
        calls.append("run:\(spec.name)")
        let task = spec.messages.last?.content ?? ""
        eventHandler(.started(agent: spec.name, parent: nil, task: task))
        eventHandler(.toolCalled(agent: spec.name, tool: "Read", arguments: #"{"file_path":"notes.md"}"#))
        eventHandler(.toolCompleted(agent: spec.name, result: "hello"))
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        if let runError { throw runError }
        let answer = "echo: \(task)"
        eventHandler(.completed(agent: spec.name, result: answer))
        return answer
    }
}

/// Answers with the API key the runner's credentials hold for the spec's provider.
private struct KeyCheckingBackend: AgentBackend {
    var id: AgentBackendID { "key-check" }

    func validate(_ spec: AgentSpec, context: AgentBackendContext) throws {}

    func run(_ spec: AgentSpec, context: AgentBackendContext, eventHandler: @escaping (AgentEvent) -> Void) async throws -> String {
        guard let registration = context.providers.registration(for: spec.provider) else { return "" }
        return context.credentials.apiKey(for: registration) ?? ""
    }
}

private struct BackendFailure: Error, LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

final class AgentBackendTests: XCTestCase {
    private let openAI = LangToolsProviderID(rawValue: "openai")

    private func spec(backend: AgentBackendID? = "echo", timeout: Double? = nil) -> AgentSpec {
        AgentSpec(name: "Coder", instructions: "Fix the bug.", provider: openAI, model: "gpt-4o", backend: backend, messages: [.user("Make the tests pass.")], timeoutSeconds: timeout)
    }

    // No credentials, so any run that reaches the LangTools loop's provider check fails.
    private func runner(_ backends: [any AgentBackend], onEvent: @escaping (AgentRunResult.Event) -> Void = { _ in }) -> AgentRunner {
        AgentRunner(providers: .builtIn, credentials: .keys([:]), backends: AgentBackendRegistry(backends), onEvent: onEvent)
    }

    // MARK: - Spec

    func testSpecWithoutBackendEncodesAsBefore() throws {
        let plain = spec(backend: nil)
        XCTAssertFalse(String(decoding: try plain.encoded(), as: UTF8.self).contains("backend"))
        XCTAssertNil(try AgentSpec.decode(from: plain.encoded()).backend)
    }

    func testBackendDecodesAndRoundTrips() throws {
        let json = #"""
        {"name": "Coder", "instructions": "Fix it.", "provider": "anthropic", "model": "claude-sonnet-4-6",
         "backend": "claude-agent", "messages": [{"role": "user", "content": "go"}]}
        """#
        let spec = try AgentSpec.decode(from: Data(json.utf8))
        XCTAssertEqual(spec.backend, AgentBackendID(rawValue: "claude-agent"))
        XCTAssertEqual(try AgentSpec.decode(from: spec.encoded()), spec)
    }

    func testSpecVersionFollowsTheBackend() throws {
        XCTAssertEqual(AgentSpec.currentVersion, 2)
        XCTAssertEqual(spec(backend: nil).version, 1)
        XCTAssertEqual(spec(backend: .langTools).version, 1)
        XCTAssertEqual(spec(backend: "echo").version, 2)
        XCTAssertTrue(String(decoding: try spec(backend: nil).encoded(), as: UTF8.self).contains(#""version" : 1"#))

        let json = #"""
        {"name": "Coder", "instructions": "Fix it.", "provider": "anthropic", "model": "claude-sonnet-4-6",
         "backend": "claude-agent", "messages": [{"role": "user", "content": "go"}]}
        """#
        XCTAssertEqual(try AgentSpec.decode(from: Data(json.utf8)).version, 2)
    }

    func testVersionOneSpecCannotNameABackend() {
        var old = spec(backend: "echo")
        old.version = 1
        XCTAssertThrowsError(try old.validateStructure()) { error in
            XCTAssertTrue(error.localizedDescription.contains("needs spec version 2"))
        }
        var langTools = spec(backend: .langTools)
        langTools.version = 1
        XCTAssertNoThrow(try langTools.validateStructure())
    }

    func testDelegateMustRunOnParentsBackend() {
        var root = spec()
        root.delegates = [AgentSpec(name: "Helper", instructions: "x", provider: openAI, model: "gpt-4o", backend: "other", messages: [])]
        XCTAssertThrowsError(try root.validateStructure())

        root.delegates[0].backend = nil
        XCTAssertNoThrow(try root.validateStructure())
        root.delegates[0].backend = "echo"
        XCTAssertNoThrow(try root.validateStructure())
    }

    func testDelegateMayNameTheDefaultBackend() {
        var root = spec(backend: nil)
        root.delegates = [AgentSpec(name: "Helper", instructions: "x", provider: openAI, model: "gpt-4o", backend: .langTools, messages: [])]
        XCTAssertNoThrow(try root.validateStructure())
    }

    // MARK: - Choosing a backend

    func testRegistryAlwaysHasLangToolsLoop() {
        let registry = AgentBackendRegistry([EchoBackend()])
        XCTAssertEqual(registry.ids, ["echo", .langTools])
        XCTAssertTrue(registry.backend(for: .langTools) is LangToolsAgentBackend)
        XCTAssertNil(registry.backend(for: "nope"))
        XCTAssertEqual(AgentBackendRegistry().ids, [.langTools])
    }

    func testRegisterReplacesSameID() {
        var registry = AgentBackendRegistry([EchoBackend()])
        registry.register(EchoBackend(validationError: BackendFailure(message: "second")))
        XCTAssertEqual(registry.all.count, 2)
        XCTAssertNotNil((registry.backend(for: "echo") as? EchoBackend)?.validationError)
    }

    func testSpecWithoutBackendRunsOnLangToolsLoop() {
        let runner = runner([EchoBackend()])
        // The LangTools loop checks the provider's key; there is none here.
        XCTAssertThrowsError(try runner.validate(spec(backend: nil))) { error in
            XCTAssertEqual(error as? AgentRuntimeError, .missingCredential(provider: "openai", environmentVariable: "OPENAI_API_KEY"))
        }
    }

    func testRegisteredBackendCanReplaceLangToolsLoop() {
        let replacement = EchoBackend(id: .langTools)
        XCTAssertNoThrow(try runner([replacement]).validate(spec(backend: nil)))
        XCTAssertEqual(replacement.calls.values, ["validate:Coder"])
    }

    func testUnknownBackendIsInvalidAndListsAlternatives() async {
        let result = await runner([EchoBackend()]).run(spec(backend: "nope"))
        XCTAssertEqual(result.status, .invalid)
        XCTAssertEqual(result.error, AgentRuntimeError.unknownBackend("nope", available: ["echo", "langtools"]).localizedDescription)
    }

    func testStructureIsCheckedBeforeTheBackend() async {
        let backend = EchoBackend()
        var invalid = spec()
        invalid.messages = []
        let result = await runner([backend]).run(invalid)
        XCTAssertEqual(result.status, .invalid)
        XCTAssertEqual(backend.calls.values, [])
    }

    // MARK: - Running

    func testCustomBackendRunsWithoutTouchingProvider() async {
        let backend = EchoBackend()
        let streamed = CallLog()
        let result = await runner([backend], onEvent: { streamed.append($0.kind.rawValue) }).run(spec())

        XCTAssertEqual(result.status, .completed, result.error ?? "")
        XCTAssertEqual(result.output, "echo: Make the tests pass.")
        XCTAssertEqual(result.agent, "Coder")
        XCTAssertEqual(backend.calls.values, ["validate:Coder", "run:Coder"])
        XCTAssertEqual(result.events.map(\.kind), [.started, .toolCalled, .toolCompleted, .completed])
        XCTAssertEqual(result.events[1].tool, "Read")
        XCTAssertEqual(streamed.values, ["started", "toolCalled", "toolCompleted", "completed"])
    }

    func testBackendValidationFailureIsInvalid() async {
        let backend = EchoBackend(validationError: BackendFailure(message: "claude not found"))
        let result = await runner([backend]).run(spec())
        XCTAssertEqual(result.status, .invalid)
        XCTAssertEqual(result.error, "claude not found")
        XCTAssertEqual(backend.calls.values, ["validate:Coder"])
    }

    func testBackendRunFailureIsFailedWithEventsSoFar() async {
        let result = await runner([EchoBackend(runError: BackendFailure(message: "exit 1"))]).run(spec())
        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.error, "exit 1")
        XCTAssertEqual(result.events.map(\.kind), [.started, .toolCalled, .toolCompleted])
    }

    func testSpecTimeoutAppliesToCustomBackend() async {
        let started = Date()
        let result = await runner([EchoBackend(delay: 10)]).run(spec(timeout: 0.3))
        XCTAssertEqual(result.status, .timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testBackendReceivesRunnersCredentials() async throws {
        let backend = KeyCheckingBackend()
        let runner = AgentRunner(providers: .builtIn, credentials: .keys([openAI: "sk-runner"]), backends: AgentBackendRegistry([backend]))
        let result = await runner.run(spec(backend: "key-check"))
        XCTAssertEqual(result.output, "sk-runner", result.error ?? "")
    }

    func testCommandListsBackends() async {
        let output = CallLog()
        let command = AgentRuntimeCommand(providers: .builtIn, backends: AgentBackendRegistry([EchoBackend()]), environment: [:], standardOutput: { output.append($0) }, standardError: { _ in })
        let status = await command.run(["backends"])
        XCTAssertEqual(status, AgentRuntimeCommand.ExitCode.success.rawValue)
        XCTAssertEqual(output.values, ["echo", "langtools"])
    }

    func testCommandPassesBackendsToRunner() async throws {
        let output = CallLog()
        let specJSON = try spec().encoded()
        let command = AgentRuntimeCommand(
            providers: .builtIn,
            backends: AgentBackendRegistry([EchoBackend()]),
            environment: [:],
            readFile: { _ in specJSON },
            standardOutput: { output.append($0) },
            standardError: { _ in }
        )
        let status = await command.run(["run", "spec.json", "--quiet"])
        XCTAssertEqual(status, AgentRuntimeCommand.ExitCode.success.rawValue)
        XCTAssertEqual(try AgentRunResult.decode(from: Data(output.values.joined().utf8)).output, "echo: Make the tests pass.")
    }
}
