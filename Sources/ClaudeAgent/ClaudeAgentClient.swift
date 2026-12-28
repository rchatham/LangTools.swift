//
//  ClaudeAgentClient.swift
//  ClaudeAgent
//
//  Runs the `claude` CLI headless, one process per run, and streams its messages.
//

import Foundation

#if os(macOS) || os(Linux)
public struct ClaudeAgentClient: Sendable {
    /// The CLI reads at most this much from stdin.
    public static let maximumPromptBytes = 10 * 1_048_576

    public var executableURL: URL
    /// The child's whole environment. See `ClaudeAgentEnvironment.make`.
    public var environment: [String: String]
    /// The directory the agent works in. Nil uses the host process's directory.
    public var workingDirectory: URL?
    /// Stops a run that takes longer than this, in seconds.
    public var timeout: TimeInterval?
    /// How long a cancelled or timed-out run gets to exit after SIGINT before SIGTERM.
    public var terminationGracePeriod: TimeInterval
    public var maximumLineBytes: Int
    /// Decides tool calls that need permission. When set, each run starts a local MCP server
    /// for the CLI's `--permission-prompt-tool` and stops it when the run ends. This replaces
    /// `ClaudeAgentOptions.permissionPromptTool`. Nil leaves prompts to the permission mode,
    /// which denies them in the default mode.
    public var permissionHandler: ClaudeAgentPermissionHandler?

    public init(
        executableURL: URL,
        environment: [String: String] = ClaudeAgentEnvironment.make(parent: ProcessInfo.processInfo.environment),
        workingDirectory: URL? = nil,
        timeout: TimeInterval? = nil,
        terminationGracePeriod: TimeInterval = 2,
        maximumLineBytes: Int = ClaudeAgentStreamParser.defaultMaximumLineBytes,
        permissionHandler: ClaudeAgentPermissionHandler? = nil
    ) {
        self.executableURL = executableURL
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.timeout = timeout
        self.terminationGracePeriod = terminationGracePeriod
        self.maximumLineBytes = maximumLineBytes
        self.permissionHandler = permissionHandler
    }

    /// A client for the first `claude` on the parent's PATH.
    public init(
        environment: [String: String] = ClaudeAgentEnvironment.make(parent: ProcessInfo.processInfo.environment),
        workingDirectory: URL? = nil,
        timeout: TimeInterval? = nil,
        permissionHandler: ClaudeAgentPermissionHandler? = nil
    ) throws {
        guard let url = Self.locateExecutable(path: environment["PATH"]) else { throw ClaudeAgentError.executableNotFound }
        self.init(executableURL: url, environment: environment, workingDirectory: workingDirectory, timeout: timeout, permissionHandler: permissionHandler)
    }

    /// The first executable file named `name` in a colon-separated `path`.
    public static func locateExecutable(named name: String = "claude", path: String?) -> URL? {
        for directory in (path ?? "").split(separator: ":") where !directory.isEmpty {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    // Writing to a pipe whose reader has exited raises SIGPIPE, which would end this process.
    // Ignored once, writes to a closed pipe fail with EPIPE instead.
    private static let ignoreBrokenPipe: Void = { signal(SIGPIPE, SIG_IGN) }()

    /// Starts a run and streams its events. The stream ends after the `result` event
    /// once the process exits, and throws if the process fails before sending one.
    /// Cancelling the consuming task stops the process.
    public func stream(prompt: String, options: ClaudeAgentOptions = ClaudeAgentOptions()) -> AsyncThrowingStream<ClaudeAgentEvent, Error> {
        AsyncThrowingStream { continuation in
            let promptData = Data(prompt.utf8)
            guard promptData.count <= Self.maximumPromptBytes else {
                continuation.finish(throwing: ClaudeAgentError.promptTooLarge(limit: Self.maximumPromptBytes))
                return
            }
            _ = Self.ignoreBrokenPipe

            let permissions: PermissionSetup?
            do {
                permissions = try permissionHandler.map { try PermissionSetup(handler: $0) }
            } catch {
                continuation.finish(throwing: error)
                return
            }

            let process = Process()
            process.executableURL = executableURL
            process.arguments = permissions?.arguments(for: options) ?? options.arguments
            process.environment = environment
            if let workingDirectory { process.currentDirectoryURL = workingDirectory }
            let stdinPipe = Pipe(), stdoutPipe = Pipe(), stderrPipe = Pipe()
            process.standardInput = stdinPipe
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            let state = RunState()
            let grace = terminationGracePeriod
            let stop: @Sendable () -> Void = {
                guard process.isRunning else { return }
                process.interrupt()
                DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
                    if process.isRunning { process.terminate() }
                }
            }

            continuation.onTermination = { termination in
                if case .cancelled = termination { stop() }
            }

            do {
                try process.run()
            } catch {
                permissions?.tearDown()
                continuation.finish(throwing: error)
                return
            }

            DispatchQueue.global().async {
                // A CLI that exits without reading all of stdin closes the pipe; its exit
                // status and output report why, so the write error is ignored.
                try? stdinPipe.fileHandleForWriting.write(contentsOf: promptData)
                try? stdinPipe.fileHandleForWriting.close()
            }

            let stderrDrained = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                let handle = stderrPipe.fileHandleForReading
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    state.appendStderr(chunk)
                }
                stderrDrained.signal()
            }

            if let timeout {
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    guard process.isRunning, !state.sawResult else { return }
                    state.markTimedOut()
                    stop()
                }
            }

            let maximumLineBytes = maximumLineBytes
            DispatchQueue.global().async {
                var parser = ClaudeAgentStreamParser(maximumLineBytes: maximumLineBytes)
                let handle = stdoutPipe.fileHandleForReading
                var failure: Error?
                do {
                    while true {
                        let chunk = handle.availableData
                        let events: [ClaudeAgentEvent]
                        if chunk.isEmpty {
                            events = try parser.finish()
                        } else {
                            events = try parser.append(chunk)
                        }
                        for event in events {
                            if case .result = event { state.markResult() }
                            continuation.yield(event)
                        }
                        if chunk.isEmpty { break }
                    }
                } catch {
                    failure = error
                    stop()
                }
                process.waitUntilExit()
                permissions?.tearDown()
                // Give stderr a moment to drain so a failure can say why. A child process the
                // CLI started may hold the pipe open, so this doesn't wait for it forever.
                _ = stderrDrained.wait(timeout: .now() + 1)
                if let failure {
                    continuation.finish(throwing: failure)
                } else if state.timedOut {
                    continuation.finish(throwing: ClaudeAgentError.timedOut)
                } else if !state.sawResult {
                    continuation.finish(throwing: ClaudeAgentError.processFailed(
                        status: process.terminationStatus,
                        stderr: state.stderrTail
                    ))
                } else {
                    continuation.finish()
                }
            }
        }
    }

    /// Runs to the end and returns the final result, with the text of every assistant message.
    /// An error result, such as `error_max_turns`, is returned rather than thrown.
    public func perform(prompt: String, options: ClaudeAgentOptions = ClaudeAgentOptions()) async throws -> ClaudeAgentRun {
        var run = ClaudeAgentRun()
        for try await event in stream(prompt: prompt, options: options) {
            run.events.append(event)
            switch event {
            case .systemInit(let info): run.sessionID = info.sessionID
            case .assistant(let message) where message.parentToolUseID == nil: run.assistantText.append(message.text)
            case .result(let result): run.result = result
            default: break
            }
        }
        return run
    }
}

/// Everything one run sent.
public struct ClaudeAgentRun: Equatable, Sendable {
    public var sessionID: String?
    /// Text of each top-level assistant message, in order.
    public var assistantText: [String] = []
    public var result: ClaudeAgentResult?
    public var events: [ClaudeAgentEvent] = []

    public init(sessionID: String? = nil, assistantText: [String] = [], result: ClaudeAgentResult? = nil, events: [ClaudeAgentEvent] = []) {
        self.sessionID = sessionID
        self.assistantText = assistantText
        self.result = result
        self.events = events
    }
}

/// The local permission server for one run and the MCP config file that points the CLI at it.
private struct PermissionSetup {
    let server: ClaudeAgentPermissionServer
    let directory: URL
    let configURL: URL

    init(handler: @escaping ClaudeAgentPermissionHandler) throws {
        let server = try ClaudeAgentPermissionServer(handler: handler)
        // The config holds the server's token, so only this user can read it.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("claude-agent-\(UUID().uuidString)", isDirectory: true)
        let configURL = directory.appendingPathComponent("permissions-mcp.json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
            guard FileManager.default.createFile(atPath: configURL.path, contents: server.mcpConfig(), attributes: [.posixPermissions: NSNumber(value: Int16(0o600))]) else {
                throw ClaudeAgentError.permissionServerFailed("couldn't write the MCP config")
            }
        } catch {
            server.stop()
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        self.server = server
        self.directory = directory
        self.configURL = configURL
    }

    /// The run's arguments with this server's MCP config added after any of the caller's,
    /// and its tool as the permission prompt tool.
    func arguments(for options: ClaudeAgentOptions) -> [String] {
        var options = options
        let callerConfig = options.mcpConfigPath
        options.mcpConfigPath = nil
        options.permissionPromptTool = nil
        return options.arguments
            + ["--mcp-config"] + [callerConfig, configURL.path].compactMap { $0 }
            + ["--permission-prompt-tool", ClaudeAgentPermissionServer.promptToolName]
    }

    func tearDown() {
        server.stop()
        try? FileManager.default.removeItem(at: directory)
    }
}

private final class RunState: @unchecked Sendable {
    private static let stderrTailBytes = 8_192
    private let lock = NSLock()
    private var _sawResult = false
    private var _timedOut = false
    private var stderr = Data()

    var sawResult: Bool { lock.lock(); defer { lock.unlock() }; return _sawResult }
    var timedOut: Bool { lock.lock(); defer { lock.unlock() }; return _timedOut }
    var stderrTail: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func markResult() { lock.lock(); _sawResult = true; lock.unlock() }
    func markTimedOut() { lock.lock(); _timedOut = true; lock.unlock() }
    func appendStderr(_ chunk: Data) {
        lock.lock()
        stderr.append(chunk)
        if stderr.count > Self.stderrTailBytes { stderr = Data(stderr.suffix(Self.stderrTailBytes)) }
        lock.unlock()
    }
}
#endif
