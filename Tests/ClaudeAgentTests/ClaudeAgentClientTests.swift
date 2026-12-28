//
//  ClaudeAgentClientTests.swift
//  ClaudeAgentTests
//
//  Runs the client against a shell script that stands in for the CLI.
//

import XCTest
import TestUtils
@testable import ClaudeAgent

#if os(macOS) || os(Linux)
final class ClaudeAgentClientTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = try FakeClaudeCLI.makeDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Writes an executable script named `claude` and returns a client for it.
    private func fakeCLI(_ body: String = FakeClaudeCLI.recordingBody, fixture: String = ClaudeAgentFixtures.successfulRun, timeout: TimeInterval? = nil) throws -> ClaudeAgentClient {
        let script = try FakeClaudeCLI.install(in: directory, body: body, fixture: fixture)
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
        let client = try fakeCLI()
        let run = try await client.perform(prompt: "Summarize the README.", options: ClaudeAgentOptions(model: "claude-sonnet-4-6", maxTurns: 3))

        XCTAssertEqual(run.sessionID, ClaudeAgentFixtures.sessionID)
        XCTAssertEqual(run.assistantText, ["Let me look.", "The README says hello."])
        XCTAssertEqual(run.result?.text, "The README says hello.")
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
            _ = try await client.perform(prompt: "hi")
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
        """, fixture: ClaudeAgentFixtures.initLine + "\n" + ClaudeAgentFixtures.maxTurnsLine + "\n")
        let run = try await client.perform(prompt: "hi")
        XCTAssertEqual(run.result?.subtype, "error_max_turns")
    }

    func testStopsARunThatTimesOut() async throws {
        let client = try fakeCLI("""
        cat > /dev/null
        exec sleep 30
        """, timeout: 0.5)
        let start = Date()
        do {
            _ = try await client.perform(prompt: "hi")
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
            for try await _ in client.stream(prompt: "hi") { count += 1 }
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
            _ = try await client.perform(prompt: prompt)
            XCTFail("expected an error")
        } catch let error as ClaudeAgentError {
            XCTAssertEqual(error, .promptTooLarge(limit: ClaudeAgentClient.maximumPromptBytes))
        }
    }

    func testAPermissionHandlerPointsTheCLIAtALocalServer() async throws {
        var client = try fakeCLI("""
        for arg in "$@"; do
          case "$arg" in *permissions-mcp.json) cp "$arg" "$DIR/mcp.json" ;; esac
        done
        """ + "\n" + FakeClaudeCLI.recordingBody)
        client.permissionHandler = { _ in .allow }
        let options = ClaudeAgentOptions(permissionPromptTool: "mcp__other__approve", mcpConfigPath: "/tmp/mine.json")
        _ = try await client.perform(prompt: "Go", options: options)

        let args = try read("args.txt").split(separator: "\n").map(String.init)
        XCTAssertEqual(Array(args.suffix(2)), ["--permission-prompt-tool", ClaudeAgentPermissionServer.promptToolName])
        XCTAssertEqual(args.filter { $0 == "--mcp-config" }.count, 1)
        XCTAssertEqual(args.filter { $0 == "--permission-prompt-tool" }.count, 1)
        XCTAssertFalse(args.contains("mcp__other__approve"))
        let configFlag = try XCTUnwrap(args.firstIndex(of: "--mcp-config"))
        XCTAssertEqual(args[configFlag + 1], "/tmp/mine.json")
        let configPath = args[configFlag + 2]
        XCTAssertTrue(configPath.hasSuffix("permissions-mcp.json"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: configPath), "The config is removed after the run")

        let config = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("mcp.json"))) as? [String: Any])
        let entry = try XCTUnwrap((config["mcpServers"] as? [String: Any])?[ClaudeAgentPermissionServer.serverName] as? [String: Any])
        XCTAssertEqual(entry["type"] as? String, "http")
        XCTAssertTrue((entry["url"] as? String ?? "").hasPrefix("http://127.0.0.1:"))
        XCTAssertTrue(((entry["headers"] as? [String: String])?["Authorization"] ?? "").hasPrefix("Bearer "))
    }

    func testWithoutAHandlerTheArgumentsAreUnchanged() async throws {
        let client = try fakeCLI()
        let options = ClaudeAgentOptions(permissionPromptTool: "mcp__other__approve")
        _ = try await client.perform(prompt: "Go", options: options)
        XCTAssertEqual(try read("args.txt").split(separator: "\n").map(String.init), options.arguments)
    }

    func testFindsTheExecutableOnPath() throws {
        _ = try fakeCLI("true")
        XCTAssertEqual(ClaudeAgentClient.locateExecutable(path: "/nonexistent:\(directory.path)")?.path,
                       directory.appendingPathComponent("claude").path)
        XCTAssertNil(ClaudeAgentClient.locateExecutable(path: "/nonexistent"))
    }
}
#endif
