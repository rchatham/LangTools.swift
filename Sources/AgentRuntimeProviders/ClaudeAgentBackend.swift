//
//  ClaudeAgentBackend.swift
//  AgentRuntimeProviders
//
//  Runs a spec on Claude Agent: the `claude` CLI runs headless with its own agent loop and
//  tools, and its stream is reported as `AgentEvent`s. Select it with
//  `"backend": "claude-agent"`.
//

import Foundation
import LangTools
import Agents
import AgentRuntime
import ClaudeAgent
import JSON

extension Array where Element == any AgentBackend {
    /// The backends that ship with LangTools besides its own loop: `claude-agent` on macOS
    /// and Linux.
    public static var builtIn: [any AgentBackend] {
        #if os(macOS) || os(Linux)
        return [ClaudeAgentBackend()]
        #else
        return []
        #endif
    }
}

#if os(macOS) || os(Linux)
/// Runs a spec on the `claude` CLI.
///
/// How the spec maps onto a run:
/// - `model` is passed with `--model`; `provider` must be `anthropic`.
/// - `instructions` and any system messages are appended to Claude Agent's own system prompt,
///   so its built-in tools keep working.
/// - `tools` are Claude Agent tool names, such as `Read` or `Bash`, passed as `--allowedTools`.
///   They are not looked up in the runtime's `AgentToolRegistry`.
/// - `responseSchema` is passed with `--json-schema`, and the structured output is the answer.
/// - `baseURL` becomes `ANTHROPIC_BASE_URL`.
/// - `delegates` are not supported; Claude Agent has its own subagents.
///
/// The CLI authenticates with `ANTHROPIC_API_KEY`, or with Bedrock or Vertex settings, from
/// `environment`. Only the variables in `ClaudeAgentEnvironment` reach the child.
public struct ClaudeAgentBackend: AgentBackend {
    public static let id: AgentBackendID = "claude-agent"
    public var id: AgentBackendID { Self.id }

    /// Nil uses the first `claude` on the environment's `PATH`.
    public var executableURL: URL?
    /// The environment the child's environment is built from.
    public var environment: [String: String]
    /// The directory the agent works in. Nil uses this process's directory.
    public var workingDirectory: URL?
    /// Options for every run, such as `permissionMode`, `maxTurns` or `maxBudgetUSD`. The spec
    /// supplies the model, instructions, tools and schema.
    public var options: ClaudeAgentOptions

    public init(
        executableURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        workingDirectory: URL? = nil,
        options: ClaudeAgentOptions = ClaudeAgentOptions()
    ) {
        self.executableURL = executableURL
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.options = options
    }

    public func validate(_ spec: AgentSpec) throws {
        guard spec.provider.rawValue == "anthropic" else {
            throw AgentRuntimeError.invalidSpec("Spec '\(spec.name)' runs on claude-agent, which only runs Anthropic models; set provider to \"anthropic\".")
        }
        guard spec.delegates.isEmpty else {
            throw AgentRuntimeError.invalidSpec("Spec '\(spec.name)' runs on claude-agent, which doesn't run delegates.")
        }
        _ = try client(for: spec)
        let usesCloudProvider = ["CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX"].contains { !(environment[$0] ?? "").isEmpty }
        guard usesCloudProvider || !(environment["ANTHROPIC_API_KEY"] ?? "").isEmpty else {
            throw AgentRuntimeError.missingCredential(provider: "anthropic", environmentVariable: "ANTHROPIC_API_KEY")
        }
        _ = try runOptions(for: spec)
    }

    public func run(_ spec: AgentSpec, eventHandler: @escaping (AgentEvent) -> Void) async throws -> String {
        let client = try client(for: spec)
        let options = try runOptions(for: spec)
        let prompt = Self.prompt(for: spec)
        let task = spec.messages.last(where: { $0.role == .user })?.content ?? prompt
        eventHandler(.started(agent: spec.name, parent: nil, task: task))

        var final: ClaudeAgentResult?
        for try await event in client.run(prompt: prompt, options: options) {
            switch event {
            case .assistant(let message):
                for block in message.content {
                    if case .toolUse(_, let name, let input) = block {
                        eventHandler(.toolCalled(agent: spec.name, tool: name, arguments: Self.string(from: input)))
                    }
                }
            case .toolResults(let toolResults):
                for result in toolResults.results {
                    if result.isError {
                        eventHandler(.error(agent: spec.name, message: result.text))
                    } else {
                        eventHandler(.toolCompleted(agent: spec.name, result: result.text))
                    }
                }
            case .result(let result):
                final = result
            default:
                break
            }
        }

        guard let final else { throw AgentError("Claude Agent stopped without a result.") }
        guard final.isSuccess else {
            let message = final.errors.isEmpty ? (final.result ?? "Claude Agent stopped: \(final.subtype)") : final.errors.joined(separator: "\n")
            eventHandler(.completed(agent: spec.name, result: message, is_error: true))
            throw AgentError(message)
        }
        let output: String
        if spec.responseSchema != nil, let structured = final.structuredOutput {
            output = Self.string(from: structured)
        } else {
            output = final.result ?? ""
        }
        eventHandler(.completed(agent: spec.name, result: output))
        return output
    }

    private func client(for spec: AgentSpec) throws -> ClaudeAgentClient {
        var childEnvironment = ClaudeAgentEnvironment.make(parent: environment)
        if let baseURL = spec.baseURL { childEnvironment["ANTHROPIC_BASE_URL"] = baseURL.absoluteString }
        guard let executable = executableURL ?? ClaudeAgentClient.locateExecutable(path: environment["PATH"]) else {
            throw ClaudeAgentError.executableNotFound
        }
        return ClaudeAgentClient(executableURL: executable, environment: childEnvironment, workingDirectory: workingDirectory)
    }

    func runOptions(for spec: AgentSpec) throws -> ClaudeAgentOptions {
        var options = self.options
        options.model = spec.model
        var instructions: [String] = options.appendSystemPrompt.map { [$0] } ?? []
        instructions.append(spec.instructions)
        instructions += spec.messages.filter { $0.role == .system }.map(\.content)
        let systemPrompt = instructions
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        options.appendSystemPrompt = systemPrompt.isEmpty ? nil : systemPrompt
        for tool in spec.tools where !options.allowedTools.contains(tool) {
            options.allowedTools.append(tool)
        }
        if let schema = spec.responseSchema {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            options.jsonSchema = String(decoding: try encoder.encode(schema), as: UTF8.self)
        }
        return options
    }

    /// The last user message alone, or the whole conversation when there is more than one turn.
    static func prompt(for spec: AgentSpec) -> String {
        let turns = spec.messages.filter { $0.role != .system }
        guard turns.count > 1 else { return turns.first?.content ?? "" }
        return turns.map { "\($0.role == .user ? "User" : "Assistant"): \($0.content)" }.joined(separator: "\n\n")
    }

    private static func string(from json: JSON) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(json) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
#endif
