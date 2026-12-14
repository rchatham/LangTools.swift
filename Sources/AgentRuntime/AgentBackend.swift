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
    func validate(_ spec: AgentSpec) throws

    /// Runs the spec and returns the final answer. Calls `eventHandler` for each event as it
    /// happens, and should stop work when the task is cancelled.
    func run(_ spec: AgentSpec, eventHandler: @escaping (AgentEvent) -> Void) async throws -> String
}

/// LangTools' own agent loop: builds the spec's provider client and model, resolves its tools
/// and delegates, and runs `Agent.execute`. This is what every spec ran on before backends.
public struct LangToolsAgentBackend: AgentBackend {
    public var providers: AgentProviderRegistry
    public var tools: AgentToolRegistry
    public var credentials: AgentCredentials
    public var session: URLSession

    public var id: AgentBackendID { .langTools }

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

    public func validate(_ spec: AgentSpec) throws {
        _ = try prepare(spec)
    }

    public func run(_ spec: AgentSpec, eventHandler: @escaping (AgentEvent) -> Void) async throws -> String {
        let prepared = try prepare(spec)
        let context = AgentContext(
            langTool: prepared.client,
            model: prepared.model,
            messages: spec.messages.map(\.langToolsMessage),
            eventHandler: eventHandler,
            parent: nil,
            tools: nil,
            // Each SpecAgent carries its own schema; one set here would leak into delegates.
            responseSchema: nil
        )
        return try await prepared.agent.execute(context: context)
    }

    private struct Prepared {
        var client: any LangTools
        var model: any RawRepresentable
        var agent: SpecAgent
    }

    private func prepare(_ spec: AgentSpec) throws -> Prepared {
        try spec.validateStructure()
        let registration = try providers.resolve(spec.provider)
        guard let model = registration.makeModel(spec.model) else {
            throw AgentRuntimeError.unknownModel(provider: registration.id.rawValue, model: spec.model)
        }
        let agent = try SpecAgent(spec: spec, tools: tools)
        let apiKey = credentials.apiKey(for: registration)
        if registration.requiresAPIKey && apiKey == nil {
            throw AgentRuntimeError.missingCredential(provider: registration.id.rawValue, environmentVariable: registration.apiKeyEnvironmentVariable)
        }
        let client = try registration.makeClient(ProviderConfiguration(apiKey: apiKey, baseURL: spec.baseURL, session: session))
        return Prepared(client: client, model: model, agent: agent)
    }
}
