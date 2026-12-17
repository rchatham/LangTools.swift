//
//  ClaudeAgentStreamParserTests.swift
//  ClaudeAgentTests
//

import XCTest
import JSON
import TestUtils
@testable import ClaudeAgent

final class ClaudeAgentStreamParserTests: XCTestCase {
    func testDecodesAWholeRun() throws {
        var parser = ClaudeAgentStreamParser()
        let events = try parser.append(Data(ClaudeAgentFixtures.successfulRun.utf8)) + parser.finish()
        XCTAssertEqual(events.count, 7)

        guard case .systemInit(let info) = events[0] else { return XCTFail("expected init, got \(events[0])") }
        XCTAssertEqual(info.sessionID, ClaudeAgentFixtures.sessionID)
        XCTAssertEqual(info.model, "claude-sonnet-4-6")
        XCTAssertEqual(info.tools, ["Read", "Bash"])
        XCTAssertEqual(info.mcpServers, [ClaudeAgentMCPServerStatus(name: "docs", status: "connected")])
        XCTAssertEqual(info.apiKeySource, "ANTHROPIC_API_KEY")
        XCTAssertEqual(info.cliVersion, "2.1.0")
        XCTAssertEqual(info.workingDirectory, "/tmp/work")
        XCTAssertEqual(info.permissionMode, .default)

        guard case .assistant(let toolUse) = events[1] else { return XCTFail("expected assistant, got \(events[1])") }
        XCTAssertEqual(toolUse.text, "Let me look.")
        XCTAssertEqual(toolUse.stopReason, "tool_use")
        XCTAssertNil(toolUse.parentToolUseID)
        XCTAssertEqual(toolUse.content, [
            .thinking(""),
            .text("Let me look."),
            .toolUse(id: "toolu_1", name: "Read", input: .object(["file_path": .string("/tmp/work/README.md")])),
        ])

        guard case .toolResults(let results) = events[2] else { return XCTFail("expected tool results, got \(events[2])") }
        XCTAssertEqual(results.results, [ClaudeAgentToolResult(toolUseID: "toolu_1", isError: false, text: "Hello")])

        XCTAssertEqual(events[3], .textDelta("The README", sessionID: ClaudeAgentFixtures.sessionID))
        XCTAssertEqual(events[4], .apiRetry(ClaudeAgentRetry(attempt: 1, maxRetries: 10, retryDelayMilliseconds: 500, errorStatus: 529)))

        guard case .assistant(let answer) = events[5] else { return XCTFail("expected assistant, got \(events[5])") }
        XCTAssertEqual(answer.text, "The README says hello.")

        guard case .result(let result) = events[6] else { return XCTFail("expected result, got \(events[6])") }
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.text, "The README says hello.")
        XCTAssertEqual(result.turnCount, 2)
        XCTAssertEqual(result.durationMilliseconds, 2400)
        XCTAssertEqual(result.totalCostUSD, 0.0123)
        XCTAssertEqual(result.structuredOutput, .object(["answer": .string("hello")]))
    }

    func testKeepsLinesSplitAcrossChunks() throws {
        var parser = ClaudeAgentStreamParser()
        let bytes = Array(ClaudeAgentFixtures.successfulRun.utf8)
        var events: [ClaudeAgentEvent] = []
        // Seven bytes at a time splits every line, and some UTF-8 sequences, mid-way.
        var index = 0
        while index < bytes.count {
            let end = min(index + 7, bytes.count)
            events += try parser.append(Data(bytes[index..<end]))
            index = end
        }
        events += try parser.finish()
        XCTAssertEqual(events.count, 7)
        XCTAssertEqual(events[3], .textDelta("The README", sessionID: ClaudeAgentFixtures.sessionID))
    }

    func testDecodesALastLineWithoutANewline() throws {
        var parser = ClaudeAgentStreamParser()
        XCTAssertEqual(try parser.append(Data(ClaudeAgentFixtures.successLine.utf8)), [])
        let events = try parser.finish()
        XCTAssertEqual(events.count, 1)
        guard case .result = events[0] else { return XCTFail("expected result, got \(events[0])") }
    }

    func testSkipsBlankLines() throws {
        var parser = ClaudeAgentStreamParser()
        let events = try parser.append(Data("\n  \r\n\(ClaudeAgentFixtures.unknownLine)\r\n\n".utf8)) + parser.finish()
        XCTAssertEqual(events.count, 1)
    }

    func testKeepsUnknownMessagesWhole() throws {
        var parser = ClaudeAgentStreamParser()
        let events = try parser.append(Data((ClaudeAgentFixtures.unknownLine + "\n").utf8))
        guard case .other(let type, let subtype, let message) = events.first else { return XCTFail("expected other, got \(events)") }
        XCTAssertEqual(type, "system")
        XCTAssertEqual(subtype, "compact_boundary")
        XCTAssertEqual(message["uuid"], .string("u-9"))
    }

    func testDecodesAnErrorResult() throws {
        var parser = ClaudeAgentStreamParser()
        let events = try parser.append(Data((ClaudeAgentFixtures.maxTurnsLine + "\n").utf8))
        guard case .result(let result) = events.first else { return XCTFail("expected result, got \(events)") }
        XCTAssertFalse(result.isSuccess)
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.subtype, "error_max_turns")
        XCTAssertEqual(result.errors, ["Reached maximum number of turns (1)"])
        XCTAssertNil(result.text)
    }

    func testDecodesAToolResultWithStringContent() throws {
        let line = #"{"type":"user","session_id":"s","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_9","content":"denied","is_error":true}]}}"#
        let event = try ClaudeAgentEvent(line: Data(line.utf8))
        XCTAssertEqual(event, .toolResults(ClaudeAgentToolResults(
            sessionID: "s",
            parentToolUseID: nil,
            results: [ClaudeAgentToolResult(toolUseID: "toolu_9", isError: true, text: "denied")]
        )))
    }

    func testReportsAnAssistantError() throws {
        let line = #"{"type":"assistant","session_id":"s","parent_tool_use_id":null,"error":"rate_limit","message":{"role":"assistant","content":[]}}"#
        guard case .assistant(let message) = try ClaudeAgentEvent(line: Data(line.utf8)) else { return XCTFail("expected assistant") }
        XCTAssertEqual(message.error, "rate_limit")
        XCTAssertEqual(message.content, [])
    }

    func testRejectsALineThatIsNotJSON() {
        var parser = ClaudeAgentStreamParser()
        XCTAssertThrowsError(try parser.append(Data("not json\n".utf8))) { error in
            XCTAssertEqual(error as? ClaudeAgentError, .malformedLine("not json"))
        }
    }

    func testRejectsALineOverTheLimit() {
        var parser = ClaudeAgentStreamParser(maximumLineBytes: 16)
        XCTAssertThrowsError(try parser.append(Data(String(repeating: "x", count: 32).utf8))) { error in
            XCTAssertEqual(error as? ClaudeAgentError, .lineTooLong(limit: 16))
        }
    }
}
