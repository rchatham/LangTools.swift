//
//  ClaudeAgentStreamParser.swift
//  ClaudeAgent
//
//  Splits the CLI's stdout into lines and decodes each one. Output arrives in
//  chunks that can end mid-line, so the parser keeps the unfinished tail.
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
        }
    }
}

public struct ClaudeAgentStreamParser: Sendable {
    /// The longest line accepted, in bytes. A full assistant message with large tool
    /// input can be long, so the default is generous.
    public static let defaultMaximumLineBytes = 8 * 1_048_576

    public let maximumLineBytes: Int
    private var buffer = Data()

    public init(maximumLineBytes: Int = ClaudeAgentStreamParser.defaultMaximumLineBytes) {
        precondition(maximumLineBytes > 0)
        self.maximumLineBytes = maximumLineBytes
    }

    /// Adds a chunk of output and returns the events for every line it completes.
    public mutating func append(_ chunk: Data) throws -> [ClaudeAgentEvent] {
        buffer.append(chunk)
        var events: [ClaudeAgentEvent] = []
        var lineStart = buffer.startIndex
        while let newline = buffer[lineStart...].firstIndex(of: UInt8(ascii: "\n")) {
            let line = buffer[lineStart..<newline]
            lineStart = buffer.index(after: newline)
            do {
                if let event = try decode(line) { events.append(event) }
            } catch {
                buffer.removeAll()
                throw error
            }
        }
        if lineStart != buffer.startIndex { buffer = Data(buffer[lineStart...]) }
        if buffer.count > maximumLineBytes {
            buffer.removeAll()
            throw ClaudeAgentError.lineTooLong(limit: maximumLineBytes)
        }
        return events
    }

    /// Decodes whatever is left once the output has ended.
    public mutating func finish() throws -> [ClaudeAgentEvent] {
        let rest = buffer
        buffer.removeAll()
        return try decode(rest).map { [$0] } ?? []
    }

    private func decode(_ line: Data) throws -> ClaudeAgentEvent? {
        guard line.count <= maximumLineBytes else { throw ClaudeAgentError.lineTooLong(limit: maximumLineBytes) }
        let trimmed = line.drop { $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\r") || $0 == UInt8(ascii: "\t") }
        guard trimmed.contains(where: { $0 != UInt8(ascii: " ") && $0 != UInt8(ascii: "\r") && $0 != UInt8(ascii: "\t") }) else { return nil }
        return try ClaudeAgentEvent(line: Data(trimmed))
    }
}
