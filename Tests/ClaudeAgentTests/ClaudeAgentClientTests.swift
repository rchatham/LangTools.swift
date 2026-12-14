//
//  ClaudeAgentClientTests.swift
//  ClaudeAgentTests
//
//  Runs the client against a shell script that stands in for the CLI.
//

import XCTest
@testable import ClaudeAgent

#if os(macOS) || os(Linux)
final class ClaudeAgentClientTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-agent-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Writes an executable script named `claude` and returns a client for it.
    private func fakeCLI(_ body: String, fixture: String = Fixtures.successfulRun, timeout: TimeInterval? = nil) throws -> ClaudeAgentClient {
        try fixture.write(to: directory.appendingPathComponent("fixture.ndjson"), atomically: true, encoding: .utf8)
        let script = directory.appendingPathComponent("claude")
        try ("#!/bin/sh\nDIR=\"$(dirname \"$0\")\"\n" + body + "\n").write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: script.path)
        let environment = ClaudeAgentEnvironment.make(parent: [
            "PATH": "/usr/bin:/bin",
            "ANTHROPIC_API_KEY": "sk-test",
            "CLAUDE_CODE_OAUTH_TOKEN": "oauth-secret",
        ])
        return ClaudeAgentClient(executableURL: script, environment: environment, workingDirectory: directory, timeout: timeout, terminationGracePeriod: 0.5)
    }

    private func read(_ name: String) throws -> String {
        try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
    }

    func testStreamsARunAndPassesThePromptArgumentsAndEnvironment() async throws {
        let client = try fakeCLI("""
        cat > "$DIR/stdin.txt"
        printf '%s\\n' "$@" > "$DIR/args.txt"
        env > "$DIR/env.txt"
        cat "$DIR/fixture.ndjson"
        """)
        let run = try await client.complete(prompt: "Summarize the README.", options: ClaudeAgentOptions(model: "claude-sonnet-4-6", maxTurns: 3))

        XCTAssertEqual(run.sessionID, Fixtures.sessionID)
        XCTAssertEqual(run.assistantText, ["Let me look.", "The README says hello."])
        XCTAssertEqual(run.result?.result, "The README says hello.")
        XCTAssertEqual(run.events.count, 7)

        XCTAssertEqual(try read("stdin.txt"), "Summarize the README.")
        XCTAssertEqual(try read("args.txt").split(separator: "\n").map(String.init),
                       ClaudeAgentOptions(model: "claude-sonnet-4-6", maxTurns: 3).arguments)
        let env = try read("env.txt")
        XCTAssertTrue(env.contains("ANTHROPIC_API_KEY=sk-test"))
        XCTAssertFalse(env.contains("oauth-secret"))
    }

    func testFailsWithStderrWhenTheCLIExitsWithoutAResult() async throws {
        let client = try fakeCLI("""
        cat > /dev/null
        echo "Invalid API key" >&2
        exit 3
        """)
        do {
            _ = try await client.complete(prompt: "hi")
            XCTFail("expected an error")
        } catch let error as ClaudeAgentError {
            XCTAssertEqual(error, .processFailed(status: 3, stderr: "Invalid API key"))
        }
    }

    func testAnErrorResultIsNotAThrow() async throws {
        let client = try fakeCLI("""
        cat > /dev/null
        cat "$DIR/fixture.ndjson"
        exit 1
        """, fixture: Fixtures.initLine + "\n" + Fixtures.maxTurnsLine + "\n")
        let run = try await client.complete(prompt: "hi")
        XCTAssertEqual(run.result?.subtype, "error_max_turns")
    }

    func testStopsARunThatTimesOut() async throws {
        let client = try fakeCLI("""
        cat > /dev/null
        exec sleep 30
        """, timeout: 0.5)
        let start = Date()
        do {
            _ = try await client.complete(prompt: "hi")
            XCTFail("expected a timeout")
        } catch let error as ClaudeAgentError {
            XCTAssertEqual(error, .timedOut)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    func testCancellingTheConsumerStopsTheProcess() async throws {
        let client = try fakeCLI("""
        cat > /dev/null
        echo $$ > "$DIR/pid.txt"
        head -n 1 "$DIR/fixture.ndjson"
        exec sleep 30
        """)
        let task = Task {
            var count = 0
            for try await _ in client.run(prompt: "hi") { count += 1 }
            return count
        }
        // Wait for the script to start and record its pid, then cancel.
        var pid: Int32?
        for _ in 0..<50 where pid == nil {
            try await Task.sleep(nanoseconds: 100_000_000)
            pid = (try? read("pid.txt")).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        let processID = try XCTUnwrap(pid)
        task.cancel()
        _ = try? await task.value

        // `exec` keeps the pid, so the sleep is that process. It should be gone well before 30s.
        var stopped = false
        for _ in 0..<50 where !stopped {
            try await Task.sleep(nanoseconds: 100_000_000)
            stopped = kill(processID, 0) != 0
        }
        XCTAssertTrue(stopped, "the CLI process kept running after the consumer cancelled")
    }

    func testRejectsAPromptOverTheStdinLimit() async throws {
        let client = try fakeCLI("cat > /dev/null")
        let prompt = String(repeating: "x", count: ClaudeAgentClient.maximumPromptBytes + 1)
        do {
            _ = try await client.complete(prompt: prompt)
            XCTFail("expected an error")
        } catch let error as ClaudeAgentError {
            XCTAssertEqual(error, .promptTooLarge(limit: ClaudeAgentClient.maximumPromptBytes))
        }
    }

    func testFindsTheExecutableOnPath() throws {
        _ = try fakeCLI("true")
        XCTAssertEqual(ClaudeAgentClient.locateExecutable(path: "/nonexistent:\(directory.path)")?.path,
                       directory.appendingPathComponent("claude").path)
        XCTAssertNil(ClaudeAgentClient.locateExecutable(path: "/nonexistent"))
    }
}
#endif
