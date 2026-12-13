//
//  ClaudeAgentEvent.swift
//  ClaudeAgent
//
//  The messages the CLI writes in `--output-format stream-json` mode, one per line.
//  Only the fields a caller needs are typed; message types this module doesn't know
//  arrive as `.other` so a newer CLI doesn't break older code.
//

import Foundation

public enum ClaudeAgentEvent: Equatable, Sendable {
    /// The first message of a run: the session id, model and tools.
    case systemInit(ClaudeAgentSessionInfo)
    /// A complete assistant message: text, tool calls and thinking.
    case assistant(ClaudeAgentAssistantMessage)
    /// The results of tool calls, sent back to the model.
    case toolResults(ClaudeAgentToolResults)
    /// A piece of assistant text as it is written. Needs `includePartialMessages`.
    case textDelta(String, sessionID: String?)
    /// The CLI is retrying a failed API request.
    case apiRetry(ClaudeAgentRetry)
    /// The last message of a run.
    case result(ClaudeAgentResult)
    /// Any other message, kept whole.
    case other(type: String, subtype: String?, message: ClaudeAgentJSON)
}

public struct ClaudeAgentSessionInfo: Equatable, Sendable {
    public var sessionID: String
    public var model: String?
    public var cwd: String?
    public var tools: [String]
    public var mcpServers: [ClaudeAgentMCPServerStatus]
    public var permissionMode: String?
    public var apiKeySource: String?
    public var cliVersion: String?
}

public struct ClaudeAgentMCPServerStatus: Equatable, Sendable {
    public var name: String
    public var status: String
}

public enum ClaudeAgentContentBlock: Equatable, Sendable {
    case text(String)
    case toolUse(id: String, name: String, input: ClaudeAgentJSON)
    case thinking(String)
    case other(type: String, block: ClaudeAgentJSON)
}

public struct ClaudeAgentAssistantMessage: Equatable, Sendable {
    public var sessionID: String?
    /// Set when the message comes from a subagent started by this tool call.
    public var parentToolUseID: String?
    public var content: [ClaudeAgentContentBlock]
    public var model: String?
    public var stopReason: String?
    /// Set when the API request behind this message failed, such as `rate_limit`.
    public var error: String?

    /// The message's text blocks, joined.
    public var text: String {
        content.compactMap { block in
            if case .text(let text) = block { return text }
            return nil
        }.joined()
    }
}

public struct ClaudeAgentToolResult: Equatable, Sendable {
    public var toolUseID: String
    public var isError: Bool
    /// The result's text, with text blocks joined.
    public var text: String
}

public struct ClaudeAgentToolResults: Equatable, Sendable {
    public var sessionID: String?
    public var parentToolUseID: String?
    public var results: [ClaudeAgentToolResult]
}

public struct ClaudeAgentRetry: Equatable, Sendable {
    public var attempt: Int
    public var maxRetries: Int?
    public var retryDelayMilliseconds: Int?
    public var errorStatus: Int?
}

public struct ClaudeAgentResult: Equatable, Sendable {
    /// `success`, or an error such as `error_max_turns`, `error_during_execution`
    /// or `error_max_budget_usd`.
    public var subtype: String
    public var isError: Bool
    public var sessionID: String?
    /// The final answer's text, on success.
    public var result: String?
    /// The parsed answer when the run had a `jsonSchema`.
    public var structuredOutput: ClaudeAgentJSON?
    public var errors: [String]
    public var numTurns: Int?
    public var durationMilliseconds: Int?
    public var totalCostUSD: Double?
    public var stopReason: String?
    public var usage: ClaudeAgentJSON?

    public var isSuccess: Bool { subtype == "success" && !isError }
}

extension ClaudeAgentEvent {
    /// Decodes one line of stream-json output.
    public init(line: Data) throws {
        let message: ClaudeAgentJSON
        do {
            message = try JSONDecoder().decode(ClaudeAgentJSON.self, from: line)
        } catch {
            throw ClaudeAgentError.malformedLine(String(decoding: line.prefix(200), as: UTF8.self))
        }
        self.init(message: message)
    }

    init(message: ClaudeAgentJSON) {
        let type = message["type"]?.stringValue ?? ""
        let subtype = message["subtype"]?.stringValue
        let sessionID = message["session_id"]?.stringValue
        switch (type, subtype ?? "") {
        case ("system", "init"):
            guard let sessionID else { self = .other(type: type, subtype: subtype, message: message); return }
            self = .systemInit(ClaudeAgentSessionInfo(
                sessionID: sessionID,
                model: message["model"]?.stringValue,
                cwd: message["cwd"]?.stringValue,
                tools: message["tools"]?.arrayValue?.compactMap(\.stringValue) ?? [],
                mcpServers: message["mcp_servers"]?.arrayValue?.compactMap { server in
                    guard let name = server["name"]?.stringValue else { return nil }
                    return ClaudeAgentMCPServerStatus(name: name, status: server["status"]?.stringValue ?? "")
                } ?? [],
                permissionMode: message["permissionMode"]?.stringValue,
                apiKeySource: message["apiKeySource"]?.stringValue,
                cliVersion: message["claude_code_version"]?.stringValue
            ))
        case ("system", "api_retry"):
            self = .apiRetry(ClaudeAgentRetry(
                attempt: message["attempt"]?.intValue ?? 0,
                maxRetries: message["max_retries"]?.intValue,
                retryDelayMilliseconds: message["retry_delay_ms"]?.intValue,
                errorStatus: message["error_status"]?.intValue
            ))
        case ("assistant", _):
            let body = message["message"]
            self = .assistant(ClaudeAgentAssistantMessage(
                sessionID: sessionID,
                parentToolUseID: message["parent_tool_use_id"]?.stringValue,
                content: body?["content"]?.arrayValue?.map(Self.contentBlock) ?? [],
                model: body?["model"]?.stringValue,
                stopReason: body?["stop_reason"]?.stringValue,
                error: message["error"]?.stringValue
            ))
        case ("user", _):
            let content = message["message"]?["content"]?.arrayValue ?? []
            let results = content.compactMap(Self.toolResult)
            guard !results.isEmpty else { self = .other(type: type, subtype: subtype, message: message); return }
            self = .toolResults(ClaudeAgentToolResults(
                sessionID: sessionID,
                parentToolUseID: message["parent_tool_use_id"]?.stringValue,
                results: results
            ))
        case ("stream_event", _):
            let event = message["event"]
            if event?["type"]?.stringValue == "content_block_delta",
               event?["delta"]?["type"]?.stringValue == "text_delta",
               let text = event?["delta"]?["text"]?.stringValue {
                self = .textDelta(text, sessionID: sessionID)
            } else {
                self = .other(type: type, subtype: subtype, message: message)
            }
        case ("result", _):
            self = .result(ClaudeAgentResult(
                subtype: subtype ?? "",
                isError: message["is_error"]?.boolValue ?? (subtype != "success"),
                sessionID: sessionID,
                result: message["result"]?.stringValue,
                structuredOutput: message["structured_output"],
                errors: message["errors"]?.arrayValue?.compactMap(\.stringValue) ?? [],
                numTurns: message["num_turns"]?.intValue,
                durationMilliseconds: message["duration_ms"]?.intValue,
                totalCostUSD: message["total_cost_usd"]?.doubleValue,
                stopReason: message["stop_reason"]?.stringValue,
                usage: message["usage"]
            ))
        default:
            self = .other(type: type, subtype: subtype, message: message)
        }
    }

    private static func contentBlock(_ block: ClaudeAgentJSON) -> ClaudeAgentContentBlock {
        switch block["type"]?.stringValue ?? "" {
        case "text":
            return .text(block["text"]?.stringValue ?? "")
        case "tool_use":
            return .toolUse(
                id: block["id"]?.stringValue ?? "",
                name: block["name"]?.stringValue ?? "",
                input: block["input"] ?? .object([:])
            )
        case "thinking":
            return .thinking(block["thinking"]?.stringValue ?? "")
        case let type:
            return .other(type: type, block: block)
        }
    }

    private static func toolResult(_ block: ClaudeAgentJSON) -> ClaudeAgentToolResult? {
        guard block["type"]?.stringValue == "tool_result",
              let id = block["tool_use_id"]?.stringValue else { return nil }
        let text: String
        switch block["content"] {
        case .string(let value)?:
            text = value
        case .array(let parts)?:
            text = parts.compactMap { $0["type"]?.stringValue == "text" ? $0["text"]?.stringValue : nil }.joined()
        default:
            text = ""
        }
        return ClaudeAgentToolResult(toolUseID: id, isError: block["is_error"]?.boolValue ?? false, text: text)
    }
}
