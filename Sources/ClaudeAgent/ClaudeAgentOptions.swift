//
//  ClaudeAgentOptions.swift
//  ClaudeAgent
//
//  What one run of the `claude` CLI is allowed to do, turned into its flags.
//

import Foundation
import JSON

/// How the CLI handles a tool call that needs permission.
public struct ClaudeAgentPermissionMode: RawRepresentable, Hashable, Codable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }

    /// Ask the client's `permissionHandler`, or `permissionPromptTool`, and deny when there is neither.
    public static let `default`: ClaudeAgentPermissionMode = "default"
    /// Allow file edits without asking.
    public static let acceptEdits: ClaudeAgentPermissionMode = "acceptEdits"
    /// Plan only; make no changes.
    public static let plan: ClaudeAgentPermissionMode = "plan"
    /// Allow every tool without asking. Only for a sandbox you control.
    public static let bypassPermissions: ClaudeAgentPermissionMode = "bypassPermissions"
}

public struct ClaudeAgentOptions: Equatable, Sendable {
    /// Model id or alias passed to `--model`. Nil uses the CLI's default.
    public var model: String?
    /// Stops the agent loop after this many turns.
    public var maxTurns: Int?
    /// Stops the run once it has spent this much, in US dollars.
    public var maxBudgetUSD: Double?
    /// Tools the agent may use without asking, such as `Read` or `Bash(git status:*)`.
    public var allowedTools: [String]
    /// Tools the agent may never use.
    public var disallowedTools: [String]
    public var permissionMode: ClaudeAgentPermissionMode?
    /// An MCP tool, as `mcp__server__tool`, that answers permission prompts.
    public var permissionPromptTool: String?
    /// Replaces the CLI's system prompt.
    public var systemPrompt: String?
    /// Added to the end of the CLI's system prompt.
    public var appendSystemPrompt: String?
    /// Continues an earlier session by its id, from that run's `result` or `init` event.
    public var resumeSessionID: String?
    /// Path to an MCP config file, passed to `--mcp-config`.
    public var mcpConfigPath: String?
    /// A JSON Schema that the final answer must match, passed to `--json-schema`.
    /// The parsed answer arrives in `ClaudeAgentResult.structuredOutput`.
    public var jsonSchema: JSON?
    /// Streams text as it is written, as `.textDelta` events.
    public var includePartialMessages: Bool
    /// Runs with `--bare`: no hooks, CLAUDE.md, plugins or MCP discovery, and only
    /// API-key authentication. Leave this on for anything you ship to other people.
    public var bare: Bool
    /// Flags passed through as is, after the ones above.
    public var additionalArguments: [String]

    public init(
        model: String? = nil,
        maxTurns: Int? = nil,
        maxBudgetUSD: Double? = nil,
        allowedTools: [String] = [],
        disallowedTools: [String] = [],
        permissionMode: ClaudeAgentPermissionMode? = nil,
        permissionPromptTool: String? = nil,
        systemPrompt: String? = nil,
        appendSystemPrompt: String? = nil,
        resumeSessionID: String? = nil,
        mcpConfigPath: String? = nil,
        jsonSchema: JSON? = nil,
        includePartialMessages: Bool = false,
        bare: Bool = true,
        additionalArguments: [String] = []
    ) {
        self.model = model
        self.maxTurns = maxTurns
        self.maxBudgetUSD = maxBudgetUSD
        self.allowedTools = allowedTools
        self.disallowedTools = disallowedTools
        self.permissionMode = permissionMode
        self.permissionPromptTool = permissionPromptTool
        self.systemPrompt = systemPrompt
        self.appendSystemPrompt = appendSystemPrompt
        self.resumeSessionID = resumeSessionID
        self.mcpConfigPath = mcpConfigPath
        self.jsonSchema = jsonSchema
        self.includePartialMessages = includePartialMessages
        self.bare = bare
        self.additionalArguments = additionalArguments
    }

    /// The CLI arguments for a headless run that reads its prompt from stdin
    /// and writes one JSON message per line to stdout.
    public var arguments: [String] {
        var arguments: [String] = []
        if bare { arguments.append("--bare") }
        arguments += ["-p", "--output-format", "stream-json", "--verbose"]
        if includePartialMessages { arguments.append("--include-partial-messages") }
        if let model { arguments += ["--model", model] }
        if let maxTurns { arguments += ["--max-turns", String(maxTurns)] }
        if let maxBudgetUSD { arguments += ["--max-budget-usd", String(maxBudgetUSD)] }
        if !allowedTools.isEmpty { arguments += ["--allowedTools", allowedTools.joined(separator: ",")] }
        if !disallowedTools.isEmpty { arguments += ["--disallowedTools", disallowedTools.joined(separator: ",")] }
        if let permissionMode { arguments += ["--permission-mode", permissionMode.rawValue] }
        if let permissionPromptTool { arguments += ["--permission-prompt-tool", permissionPromptTool] }
        if let systemPrompt { arguments += ["--system-prompt", systemPrompt] }
        if let appendSystemPrompt { arguments += ["--append-system-prompt", appendSystemPrompt] }
        if let resumeSessionID { arguments += ["--resume", resumeSessionID] }
        if let mcpConfigPath { arguments += ["--mcp-config", mcpConfigPath] }
        if let jsonSchema { arguments += ["--json-schema", Self.compactText(jsonSchema)] }
        arguments += additionalArguments
        return arguments
    }

    /// JSON text with sorted keys and no extra whitespace, so the same schema always gives
    /// the same argument.
    static func compactText(_ json: JSON) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(json) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
