//
//  AgentRunner.swift
//  AgentRuntime
//
//  Turns an `AgentSpec` into a provider client, model and `Agent`, runs it, and
//  reports the outcome as an `AgentRunResult`.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LangTools
import Agents

public struct AgentRunner {
    public var providers: AgentProviderRegistry
    public var tools: AgentToolRegistry
    public var credentials: AgentCredentials
    public var session: URLSession
    /// Backends a spec can name in `AgentSpec.backend`. A spec with no backend runs on
    /// `LangToolsAgentBackend`, built from this runner's providers, tools, credentials and
    /// session, unless a backend here uses the ID `AgentBackendID.langTools`.
    public var backends: [any AgentBackend]
    /// Receives each event as it happens, such as to stream progress to a log.
    public var onEvent: (AgentRunResult.Event) -> Void

    public init(
        providers: AgentProviderRegistry,
        tools: AgentToolRegistry = .builtIn,
        credentials: AgentCredentials = .environment(),
        session: URLSession = URLSession(configuration: .default),
        backends: [any AgentBackend] = [],
        onEvent: @escaping (AgentRunResult.Event) -> Void = { _ in }
    ) {
        self.providers = providers
        self.tools = tools
        self.credentials = credentials
        self.session = session
        self.backends = backends
        self.onEvent = onEvent
    }

    /// Checks everything a run needs without starting it: the spec's structure, then whatever
    /// its backend checks (for LangTools' own loop: provider, model, tools and credentials).
    public func validate(_ spec: AgentSpec) throws {
        _ = try prepare(spec)
    }

    /// Runs the spec. Failures are reported in the result rather than thrown, so a
    /// caller always has a result to deliver.
    public func run(_ spec: AgentSpec) async -> AgentRunResult {
        let startedAt = Date()
        let recorder = EventRecorder(onEvent: onEvent)
        func result(_ status: AgentRunResult.Status, output: String? = nil, error: String? = nil) -> AgentRunResult {
            AgentRunResult(agent: spec.name, provider: spec.provider.rawValue, model: spec.model, status: status, output: output, error: error, events: recorder.events, startedAt: startedAt, finishedAt: Date())
        }

        let backend: any AgentBackend
        do { backend = try prepare(spec) }
        catch { return result(.invalid, error: error.localizedDescription) }

        do {
            let output = try await withTimeout(spec.timeoutSeconds) {
                try await backend.run(spec, eventHandler: { recorder.record($0) })
            }
            return result(.completed, output: output)
        } catch let error as AgentRuntimeError {
            if case .timedOut = error { return result(.timedOut, error: error.localizedDescription) }
            return result(.failed, error: error.localizedDescription)
        } catch {
            return result(.failed, error: error.localizedDescription)
        }
    }

    /// The backend that runs a spec with this `AgentSpec.backend`, or nil when none is registered.
    public func backend(for id: AgentBackendID?) -> (any AgentBackend)? {
        let id = id ?? .langTools
        if let backend = backends.first(where: { $0.id == id }) { return backend }
        guard id == .langTools else { return nil }
        return LangToolsAgentBackend(providers: providers, tools: tools, credentials: credentials, session: session)
    }

    /// Every backend a spec can name, including LangTools' own loop.
    public var availableBackends: [AgentBackendID] {
        Array(Set(backends.map(\.id) + [.langTools])).sorted { $0.rawValue < $1.rawValue }
    }

    private func prepare(_ spec: AgentSpec) throws -> any AgentBackend {
        try spec.validateStructure()
        guard let backend = backend(for: spec.backend) else {
            throw AgentRuntimeError.unknownBackend(spec.backend?.rawValue ?? AgentBackendID.langTools.rawValue, available: availableBackends.map(\.rawValue))
        }
        try backend.validate(spec)
        return backend
    }
}

/// An `Agent` built from a spec, with its tools and delegates resolved.
struct SpecAgent: Agent {
    let name: String
    let description: String
    let instructions: String
    let tools: [any LangToolsTool]?
    let delegateAgents: [any Agent]
    let responseSchema: JSONSchema?

    init(spec: AgentSpec, tools registry: AgentToolRegistry) throws {
        name = spec.name
        description = spec.description
        instructions = spec.instructions
        let resolved = try registry.resolve(spec.tools)
        tools = resolved.isEmpty ? nil : resolved
        delegateAgents = try spec.delegates.map { try SpecAgent(spec: $0, tools: registry) }
        responseSchema = spec.responseSchema
    }
}

/// Returns when the operation finishes or the time is up, whichever is first. On timeout the
/// operation is cancelled but not waited for, so a call that ignores cancellation (such as a
/// stalled request) can't hold the run past its limit.
private func withTimeout<T: Sendable>(_ seconds: Double?, _ operation: @escaping () async throws -> T) async throws -> T {
    guard let seconds else { return try await operation() }
    let race = Race<T>()
    let work = Task { race.finish(with: await Result(catching: operation)) }
    let timer = Task {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        race.finish(with: .failure(AgentRuntimeError.timedOut(seconds: seconds)))
    }
    defer { work.cancel(); timer.cancel() }
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { race.wait($0) }
    } onCancel: {
        race.finish(with: .failure(CancellationError()))
    }
}

/// Resumes its continuation once, with whichever result arrives first.
private final class Race<T: Sendable>: @unchecked Sendable {  // State is behind `lock`.
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var result: Result<T, Error>?

    func wait(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func finish(with result: Result<T, Error>) {
        lock.lock()
        guard self.result == nil else { lock.unlock(); return }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

extension Result where Failure == Error {
    fileprivate init(catching body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}

private final class EventRecorder: @unchecked Sendable {  // State is behind `lock`.
    private let lock = NSLock()
    private var recorded: [AgentRunResult.Event] = []
    private let onEvent: (AgentRunResult.Event) -> Void

    init(onEvent: @escaping (AgentRunResult.Event) -> Void) { self.onEvent = onEvent }

    var events: [AgentRunResult.Event] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    func record(_ agentEvent: AgentEvent) {
        let event = AgentRunResult.Event(agentEvent)
        lock.lock()
        recorded.append(event)
        lock.unlock()
        onEvent(event)
    }
}

extension AgentSpec.Message {
    var langToolsMessage: any LangToolsMessage {
        let role: LangToolsRoleImpl = switch self.role {
        case .system: .system
        case .user: .user
        case .assistant: .assistant
        }
        return LangToolsMessageImpl<LangToolsTextContent>(role: role, string: content)
    }
}
