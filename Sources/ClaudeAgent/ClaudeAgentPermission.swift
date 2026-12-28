//
//  ClaudeAgentPermission.swift
//  ClaudeAgent
//
//  A tool call the CLI asks the app about, and the app's answer.
//

import Foundation
import JSON

/// A tool call that needs the app's permission before it runs, such as a `Bash` command or
/// an `Edit` that no allowed tool or permission mode already covers.
public struct ClaudeAgentPermissionRequest: Equatable, Sendable {
    /// The tool's name, such as `Bash`, `Edit` or `mcp__github__create_issue`.
    public var toolName: String
    /// The arguments the agent wants to call the tool with, such as `{"command": "rm -rf build"}`.
    public var input: JSON
    /// The tool call's id, matching the `toolUse` block in the assistant message.
    public var toolUseID: String?

    public init(toolName: String, input: JSON = .object([:]), toolUseID: String? = nil) {
        self.toolName = toolName
        self.input = input
        self.toolUseID = toolUseID
    }
}

/// The app's answer to a `ClaudeAgentPermissionRequest`.
public enum ClaudeAgentPermissionDecision: Equatable, Sendable {
    /// Runs the tool. With `updatedInput` it runs with those arguments instead of the agent's.
    case allow(updatedInput: JSON?)
    /// Doesn't run the tool. The agent sees `message` and can try something else.
    case deny(message: String)

    /// Runs the tool with the agent's own arguments.
    public static let allow = ClaudeAgentPermissionDecision.allow(updatedInput: nil)
}

/// Decides each tool call that needs permission. It may take as long as a person needs;
/// the run waits for the answer. It is called on a background thread, and its task is
/// cancelled if the run ends first.
public typealias ClaudeAgentPermissionHandler = @Sendable (ClaudeAgentPermissionRequest) async -> ClaudeAgentPermissionDecision
