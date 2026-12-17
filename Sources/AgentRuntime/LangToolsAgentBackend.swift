//
//  LangToolsAgentBackend.swift
//  AgentRuntime
//
//  LangTools' own agent loop, and the default backend: it turns a spec into a provider
//  client, model and `Agent`, and runs `Agent.execute` in this process.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LangTools
import Agents

/// Builds the spec's provider client and model, resolves its tools and delegates, and runs
/// `Agent.execute`. This is what every spec ran on before backends.
public struct LangToolsAgentBackend: AgentBackend {
    public var id: AgentBackendID { .langTools }

    public init() {}

    public func validate(_ spec: AgentSpec, context: AgentBackendContext) throws {
        _ = try prepare(spec, context: context)
    }

    public func run(_ spec: AgentSpec, context: AgentBackendContext, eventHandler: @escaping (AgentEvent) -> Void) async throws -> String {
        let prepared = try prepare(spec, context: context)
        let agentContext = AgentContext(
            langTool: prepared.client,
            model: prepared.model,
            messages: spec.messages.map(\.langToolsMessage),
            eventHandler: eventHandler,
            parent: nil,
            tools: nil,
            // Each SpecAgent carries its own schema; one set here would leak into delegates.
            responseSchema: nil
        )
        return try await prepared.agent.execute(context: agentContext)
    }

    private struct Prepared {
        var client: any LangTools
        var model: any RawRepresentable
        var agent: SpecAgent
    }

    private func prepare(_ spec: AgentSpec, context: AgentBackendContext) throws -> Prepared {
        let registration = try context.providers.resolve(spec.provider)
        guard let model = registration.makeModel(spec.model) else {
            throw AgentRuntimeError.unknownModel(provider: registration.id.rawValue, model: spec.model)
        }
        let agent = try SpecAgent(spec: spec, tools: context.tools)
        let apiKey = context.credentials.apiKey(for: registration)
        if registration.requiresAPIKey && apiKey == nil {
            throw AgentRuntimeError.missingCredential(provider: registration.id.rawValue, environmentVariable: registration.apiKeyEnvironmentVariable)
        }
        let client = try registration.makeClient(ProviderConfiguration(apiKey: apiKey, baseURL: spec.baseURL, session: context.session))
        return Prepared(client: client, model: model, agent: agent)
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
