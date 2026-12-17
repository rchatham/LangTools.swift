//
//  AgentBackend.swift
//  AgentRuntime
//
//  A backend is what actually runs a spec. The default is LangTools' own agent loop,
//  which calls the spec's provider and runs its tools in this process. Another backend
//  can hand the whole run to an outside agent that runs its own loop and tools, such as
//  a CLI. Every backend reports progress as `AgentEvent`s, so the runner, its result and
//  its webhook delivery look the same whichever backend ran the spec.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LangTools
import Agents

/// Names the backend that runs a spec, such as `"langtools"`.
public struct AgentBackendID: RawRepresentable, Hashable, Codable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        self.init(rawValue: value)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        rawValue = try container.decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }

    /// LangTools' own agent loop, calling the spec's provider. A spec with no `backend` runs here.
    public static let langTools: AgentBackendID = "langtools"
}

/// What the runner hands a backend for each spec: the providers, tools and credentials it was
/// built with. A backend that runs its own loop may need only the credentials.
public struct AgentBackendContext {
    public var providers: AgentProviderRegistry
    public var tools: AgentToolRegistry
    public var credentials: AgentCredentials
    public var session: URLSession

    public init(
        providers: AgentProviderRegistry,
        tools: AgentToolRegistry = .builtIn,
        credentials: AgentCredentials = .environment(),
        session: URLSession = URLSession(configuration: .default)
    ) {
        self.providers = providers
        self.tools = tools
        self.credentials = credentials
        self.session = session
    }
}

/// Runs an `AgentSpec` from start to finish.
///
/// `AgentRunner` checks the spec's structure, picks the backend named by `AgentSpec.backend`,
/// applies the spec's timeout and records the events, so a backend only has to run the agent.
public protocol AgentBackend {
    /// Matches `AgentSpec.backend`.
    var id: AgentBackendID { get }

    /// Checks everything this backend needs to run the spec without starting it, such as a
    /// provider, a model, tools, credentials or an executable. The spec's structure has
    /// already been checked.
    func validate(_ spec: AgentSpec, context: AgentBackendContext) throws

    /// Runs the spec and returns the final answer. Calls `eventHandler` for each event as it
    /// happens, and should stop work when the task is cancelled.
    func run(_ spec: AgentSpec, context: AgentBackendContext, eventHandler: @escaping (AgentEvent) -> Void) async throws -> String
}

/// The backends a spec can name. It always has LangTools' own loop under
/// `AgentBackendID.langTools`, which a backend registered with that ID replaces.
public struct AgentBackendRegistry {
    private var backends: [AgentBackendID: any AgentBackend] = [:]

    public init(_ backends: [any AgentBackend] = []) {
        register(LangToolsAgentBackend())
        for backend in backends { register(backend) }
    }

    /// Replaces any backend with the same ID.
    public mutating func register(_ backend: any AgentBackend) {
        backends[backend.id] = backend
    }

    public func backend(for id: AgentBackendID) -> (any AgentBackend)? { backends[id] }

    public var ids: [AgentBackendID] { backends.keys.sorted { $0.rawValue < $1.rawValue } }

    public var all: [any AgentBackend] { ids.compactMap { backends[$0] } }

    func resolve(_ id: AgentBackendID) throws -> any AgentBackend {
        guard let backend = backends[id] else {
            throw AgentRuntimeError.unknownBackend(id.rawValue, available: ids.map(\.rawValue))
        }
        return backend
    }
}
