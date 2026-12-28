//
//  ClaudeAgentError.swift
//  ClaudeAgent
//
//  Errors from starting the CLI, reading its output, and running it to the end.
//

import Foundation

public enum ClaudeAgentError: Error, Equatable, LocalizedError {
    /// No `claude` executable was found on PATH.
    case executableNotFound
    /// A line of output was not JSON. Holds its start.
    case malformedLine(String)
    /// A line of output was longer than the parser allows.
    case lineTooLong(limit: Int)
    /// The prompt is larger than the CLI reads from stdin.
    case promptTooLarge(limit: Int)
    /// The CLI exited before sending a result.
    case processFailed(status: Int32, stderr: String)
    /// The run took longer than its timeout and was stopped.
    case timedOut
    /// The output ended without a `result` message.
    case noResult
    /// The run ended with an error result, such as `error_max_turns`. Holds the result's
    /// subtype and its error messages.
    case runFailed(subtype: String, errors: [String])
    /// The local server that answers permission prompts couldn't start. Holds why.
    case permissionServerFailed(String)

    public var errorDescription: String? {
        switch self {
        case .executableNotFound:
            return "Could not find the `claude` executable. Install it and make sure it is on PATH, or set executableURL."
        case .malformedLine(let start):
            return "The CLI wrote a line that is not JSON: \(start)"
        case .lineTooLong(let limit):
            return "The CLI wrote a line longer than \(limit) bytes."
        case .promptTooLarge(let limit):
            return "The prompt is larger than the \(limit) bytes the CLI reads from stdin."
        case .processFailed(let status, let stderr):
            return "The CLI exited with status \(status) before sending a result\(stderr.isEmpty ? "" : ": \(stderr)")"
        case .timedOut:
            return "The run took longer than its timeout and was stopped."
        case .noResult:
            return "The CLI stopped without sending a result."
        case .runFailed(let subtype, let errors):
            return errors.isEmpty ? "The run stopped with \(subtype)." : errors.joined(separator: "\n")
        case .permissionServerFailed(let reason):
            return "The local server for permission prompts couldn't start: \(reason)"
        }
    }
}
