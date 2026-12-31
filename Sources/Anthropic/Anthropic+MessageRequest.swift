//
//  Anthropic+Message.swift
//  Anthropic
//
//  Created by Reid Chatham on 12/7/23.
//

import Foundation
import LangTools


public extension Anthropic {
    func performMessageRequest(messages: [Message], model: Model = .claude46Sonnet, stream: Bool = false, completion: @escaping (Result<Anthropic.MessageResponse, Error>) -> Void, didCompleteStreaming: ((Error?) -> Void)? = nil) {
        perform(request: Anthropic.MessageRequest(model: model, messages: Self.toAnthropicMessages(messages), stream: stream, system: Self.toAnthropicSystemMessage(messages)), completion: completion, didCompleteStreaming: didCompleteStreaming)
    }

    static func chatRequest(model: any RawRepresentable, messages: [any LangToolsMessage], tools: [any LangToolsTool]?, responseSchema: JSONSchema?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) throws -> any LangToolsChatRequest {
        guard let model = model as? Model else { throw LangToolsError.invalidArgument("Unsupported model \(model)") }
        var request = MessageRequest(model: model, messages: toAnthropicMessages(messages), system: toAnthropicSystemMessage(messages), tools: tools?.map { Tool($0) }, toolEventHandler: toolEventHandler)
        request.responseSchema = responseSchema
        return request
    }

    static func toAnthropicMessages(_ messages: [any LangToolsMessage]) -> [Anthropic.Message] {
        messages
            .filter { !$0.role.isSystem && !$0.role.isTool }
            .compactMap { message in
                if let native = message as? Anthropic.Message { return native }
                // A converted message can come out empty, e.g. an OpenAI assistant turn that
                // only carried tool calls. Anthropic rejects empty content, so drop it.
                let converted = Anthropic.Message(message)
                return converted.content.isEmpty ? nil : converted
            }
    }

    static func toAnthropicSystemMessage(_ messages: [any LangToolsMessage]) -> String? {
        return messages.filter { $0.role.isSystem }.reduce("") { (!$0.isEmpty ? $0 + "\n---\n" : "") + $1.content.text }
    }
}

extension Anthropic {
    public struct MessageRequest: Codable, LangToolsChatRequest, LangToolsStreamableRequest, LangToolsToolCallingRequest, LangToolsStructuredOutputRequest {
        public typealias LangTool = Anthropic
        public typealias Response = MessageResponse
        public static var endpoint: String { "messages" }

        public let model: Model
        public var messages: [Message]
        let max_tokens: Int
        let metadata: Metadata?
        let stop_sequences: [String]?
        public var stream: Bool?
        let system: String?
        let temperature: Double?
        public let tools: [Tool]?
        let tool_choice: ToolChoice?
        let top_k: Int?
        let top_p: Double?

        /// Structured output config. When set, the model will return JSON matching the schema.
        public var output_config: OutputConfig?

        @CodableIgnored
        public var toolEventHandler: ((LangToolsToolEvent) -> Void)?

        /// Another provider serving this format, and the model ID sent there; nil for Anthropic. Not encoded.
        @CodableIgnored public internal(set) var providerID: LangToolsProviderID?
        @CodableIgnored public internal(set) var providerModelID: String?

        /// A copy routed to another provider's Messages endpoint, optionally with its model ID.
        public func routed(to providerID: LangToolsProviderID, modelID: String? = nil) -> Self {
            var request = self
            request.providerID = providerID
            request.providerModelID = modelID
            return request
        }

        // MARK: - LangToolsStructuredOutputRequest

        /// The response schema for structured output. Setting this automatically populates `output_config`.
        public var responseSchema: JSONSchema? {
            get { output_config?.format.schema }
            set {
                output_config = newValue.map { OutputConfig(schema: $0) }
            }
        }

        /// Returns `true` when the request is configured with a structured output schema.
        public var usesStructuredOutput: Bool { output_config != nil }

        // MARK: - OutputConfig / OutputFormat

        /// Represents the `output_config` field in an Anthropic messages request.
        /// Encodes as `{ "format": { "type": "json_schema", "schema": { ... } } }`.
        public struct OutputConfig: Codable {
            /// The format specification nested under `output_config`.
            public let format: OutputFormat

            public init(schema: JSONSchema) {
                self.format = OutputFormat(schema: schema)
            }
        }

        /// The nested format object inside `output_config`.
        public struct OutputFormat: Codable {
            /// Always `"json_schema"` — the only currently supported type.
            public let type: String
            /// The JSON Schema the model must conform to.
            public let schema: JSONSchema

            public init(schema: JSONSchema) {
                self.type = "json_schema"
                self.schema = schema
            }
        }

        public init(model: Anthropic.Model, messages: [any LangToolsMessage]) {
            self.init(model: model, messages: toAnthropicMessages(messages), system: toAnthropicSystemMessage(messages))
        }

        public init(model: Model, messages: [Message], max_tokens: Int = 4096, metadata: Metadata? = nil, stop_sequences: [String]? = nil, stream: Bool? = nil, system: String? = nil, temperature: Double? = nil, tools: [Tool]? = nil, tool_choice: ToolChoice? = nil, top_k: Int? = nil, top_p: Double? = nil, output_config: OutputConfig? = nil, toolEventHandler: @escaping (LangToolsToolEvent) -> Void = {_ in}) {
            self.model = model
            self.messages = messages
            self.max_tokens = max_tokens
            self.metadata = metadata
            self.stop_sequences = stop_sequences
            self.stream = stream
            self.system = system
            self.temperature = temperature
            self.tools = tools
            self.tool_choice = tool_choice
            self.top_k = top_k
            self.top_p = top_p
            self.output_config = output_config
            self.toolEventHandler = toolEventHandler
        }

        public enum ToolChoice: Codable {
            case auto, `any`, tool(String)

            public func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                switch self {
                case .auto: try container.encode("auto", forKey: .type)
                case .any: try container.encode("any", forKey: .type)
                case .tool(let name): try container.encode("tool", forKey: .type)
                    try container.encode(name, forKey: .name)
                }
            }

            public init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                switch try container.decode(String.self, forKey: .type) {
                case "auto": self = .auto
                case "any": self = .any
                case "tool": self = .tool(try container.decode(String.self, forKey: .name))
                default: throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Invalid string value")
                }
            }

            enum CodingKeys: String, CodingKey {
                case type, name
            }
        }

        public struct Metadata: Codable {
            let user_id: String?
        }
    }

    public struct MessageResponse: Codable, LangToolsStreamableChatResponse, LangToolsToolCallingResponse, LangToolsStructuredOutputResponse {

        public var message: Anthropic.Message? {
            messageInfo.flatMap { Message(role: $0.role, content: $0.content) }
        }

        /// The raw text content of the first text block, used by `structuredOutput(as:)`.
        public var jsonContent: String? {
            guard let info = messageInfo, case .array(let blocks) = info.content else { return nil }
            for block in blocks {
                if case .text(let textContent) = block { return textContent.text }
            }
            return nil
        }

        public typealias Message = Anthropic.Message
        public typealias ToolSelection = Message.ToolSelection

        public let type: ResponseType
        public let messageInfo: MessageResponseInfo?
        public let stream: StreamResponseInfo?
        /// While combining a stream: where each stream block index sits in the accumulated
        /// content array. The two differ whenever a block is not modelled. Not encoded.
        var streamBlockPositions: [Int: Int] = [:]

        /// `true` when the model declined to respond (`stop_reason` of `refusal`), for a
        /// complete response, a combined stream, or the stream event that reports it.
        /// The content may be empty or partial; show the user a notice rather than a blank reply.
        public var isRefusal: Bool {
            messageInfo?.stop_reason == .refusal || stream?.delta?.stop_reason == .refusal
        }
        public var usage: Usage { return Usage(input_tokens: messageInfo?.usage.input_tokens, output_tokens: stream?.usage?.output_tokens ?? messageInfo?.usage.output_tokens ?? 0) }

        init() {
            type = .empty
            messageInfo = nil
            stream = nil
        }

        init(content: Content, id: String, model: String, role: Role, stop_reason: StopReason?, stop_sequence: String?, type: ResponseType, usage: Usage) {
            self.type = type
            messageInfo = MessageResponseInfo(content: content, id: id, model: model, role: role, stop_reason: stop_reason, stop_sequence: stop_sequence, type: type, usage: usage)
            stream = nil
        }

        public enum ResponseType: String, Codable { case empty, message, message_start, message_delta, message_stop, content_block_start, content_block_delta, content_block_stop, ping }

        /// Why the model stopped. A reason this SDK does not know decodes as `.unknown`
        /// instead of failing the whole response.
        public enum StopReason: RawRepresentable, Codable, Hashable {
            case end_turn, max_tokens, stop_sequence, tool_use
            /// A long-running turn was paused; send the response back to let the model continue.
            case pause_turn
            /// The model declined to respond. See `MessageResponse.isRefusal`.
            case refusal
            case unknown(String)

            public init(rawValue: String) {
                switch rawValue {
                case "end_turn": self = .end_turn
                case "max_tokens": self = .max_tokens
                case "stop_sequence": self = .stop_sequence
                case "tool_use": self = .tool_use
                case "pause_turn": self = .pause_turn
                case "refusal": self = .refusal
                default: self = .unknown(rawValue)
                }
            }

            public var rawValue: String {
                switch self {
                case .end_turn: return "end_turn"
                case .max_tokens: return "max_tokens"
                case .stop_sequence: return "stop_sequence"
                case .tool_use: return "tool_use"
                case .pause_turn: return "pause_turn"
                case .refusal: return "refusal"
                case .unknown(let value): return value
                }
            }

            public init(from decoder: Decoder) throws {
                self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
            }

            public func encode(to encoder: Encoder) throws {
                var container = encoder.singleValueContainer()
                try container.encode(rawValue)
            }
        }

        public struct Usage: Codable {
            public let input_tokens: Int?
            public let output_tokens: Int

            init(input_tokens: Int?, output_tokens: Int) {
                self.input_tokens = input_tokens
                self.output_tokens = output_tokens
            }
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let message = try? container.decode(MessageResponseInfo.self) {
                messageInfo = message
                stream = nil
                type = message.type
            } else if let stream = try? container.decode(StreamMessageResponse.self) {
                self.stream = StreamResponseInfo(index: stream.index, delta: stream.delta, usage: stream.usage)
                messageInfo = stream.message
                type = stream.type
            } else { throw DecodingError.valueNotFound(ResponseType.self, .init(codingPath: [], debugDescription: "Failed to decode response type.")) }
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
//            if let stream = stream { try container.encode(StreamMessageResponse(type: type, message: messageInfo, index: stream.index, delta: stream.delta, usage: stream.usage)) }
//            else
            if let message = messageInfo { try container.encode(message) }
            else { throw EncodingError.invalidValue(false, .init(codingPath: [], debugDescription: "Missing stream and message data.")) }
        }

        enum CodingKeys: String, CodingKey {
            case content, id, model, role, stop_reason, stop_sequence, type, usage
        }
    }
}

extension Anthropic.MessageResponse: LangToolsStreamableResponse {
    public var delta: Delta? {
        stream?.delta
    }

    public struct MessageResponseInfo: Codable {
        public let content: Anthropic.Content
        public let id: String
        public let model: String
        public let role: Anthropic.Role
        public let stop_reason: StopReason?
        public let stop_sequence: String?
        public let type: ResponseType
        public let usage: Usage

        init(content: Anthropic.Content, id: String, model: String, role: Anthropic.Role, stop_reason: StopReason?, stop_sequence: String?, type: ResponseType, usage: Usage) {
            self.content = content
            self.id = id
            self.model = model
            self.role = role
            self.stop_reason = stop_reason
            self.stop_sequence = stop_sequence
            self.type = type
            self.usage = usage
        }
    }

    internal struct StreamMessageResponse: Codable {
        let type: ResponseType
        let message: MessageResponseInfo?
        let index: Int?
        let delta: Delta?
        let usage: Usage?

        init(type: ResponseType, message: MessageResponseInfo?, index: Int?, delta: Delta?, usage: Usage?) {
            self.type = type
            self.message = message
            self.index = index
            self.delta = delta
            self.usage = usage
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.type = try container.decode(ResponseType.self, forKey: .type)
            self.message = try container.decodeIfPresent(MessageResponseInfo.self, forKey: .message)
            self.index = try container.decodeIfPresent(Int.self, forKey: .index)
            self.delta = try container.decodeIfPresent(Delta.self, forKey: .content_block) ?? container.decodeIfPresent(Delta.self, forKey: .delta)
            self.usage = try container.decodeIfPresent(Usage.self, forKey: .usage)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(type, forKey: .type)
            try container.encodeIfPresent(message, forKey: .message)
            try container.encodeIfPresent(index, forKey: .index)
            try container.encodeIfPresent(delta, forKey: .delta)
            try container.encodeIfPresent(usage, forKey: .usage)
        }

        enum CodingKeys: CodingKey { case type, message, index, content_block, delta, usage }
    }

    public struct StreamResponseInfo {
        public let index: Int?
        public let delta: Delta?
        public let usage: Usage?
    }

    public struct Delta: Codable, LangToolsMessageDelta {
        public var role: Anthropic.Role? { .assistant }
        public var content: String? { text }

        public let type: String?
        public let text: String?

        // Tool use
        public let id: String?
        public let name: String?
//        public let input: [String:String]?
        public let partial_json: String?

        // Thinking: `thinking` and `signature` arrive as `thinking_delta` / `signature_delta`;
        // `data` is the payload of a `redacted_thinking` block. None of it is user-visible text.
        public let thinking: String?
        public let signature: String?
        public let data: String?

        public let stop_reason: StopReason?
        public let stop_sequence: String?
    }

    public static var empty: Anthropic.MessageResponse { .init() }

    public func combining(with next: Anthropic.MessageResponse) -> Anthropic.MessageResponse {
        guard type != .empty else { return next }
        guard let message = messageInfo, case .array(var array) = message.content else { return self }
        var positions = streamBlockPositions
        // Blocks are tracked by stream index, not array position: a block that is not kept
        // (an unmodelled type) would otherwise shift every later block's deltas onto the
        // wrong element or past the end of the array.
        if let index = next.stream?.index, let delta = next.stream?.delta {
            if next.type == .content_block_start {
                if let block = Self.startingBlock(for: delta) {
                    positions[index] = array.count
                    array.append(block)
                } else {
                    positions[index] = Self.unmodelledBlock  // Its deltas are ignored.
                }
            } else if let position = positions[index] ?? (index < array.count ? index : nil), array.indices.contains(position) {
                switch array[position] {
                case .text(let text):
                    if let partial_text = delta.text {
                        array[position] = .text(.init(text: text.text + partial_text))
                    }
                case .toolUse(let toolUse):
                    if let partial_json = delta.partial_json {
                        array[position] = .toolUse(.init(id: toolUse.id, name: toolUse.name, input: toolUse.input + partial_json))
                    }
                case .thinking(let thinking):
                    if delta.thinking != nil || delta.signature != nil {
                        array[position] = .thinking(.init(
                            thinking: thinking.thinking + (delta.thinking ?? ""),
                            signature: delta.signature.map { (thinking.signature ?? "") + $0 } ?? thinking.signature))
                    }
                default: break
                }
            } else if positions[index] == nil, let partial_text = delta.text {
                // A text delta with no `content_block_start` before it still opens a block.
                positions[index] = array.count
                array.append(.text(.init(text: partial_text)))
            }
        }
        var combined = Anthropic.MessageResponse(content: .array(array), id: message.id, model: message.model, role: message.role, stop_reason: message.stop_reason ?? next.stream?.delta?.stop_reason, stop_sequence: message.stop_sequence ?? next.stream?.delta?.stop_sequence, type: next.messageInfo?.type ?? message.type, usage: usage)
        combined.streamBlockPositions = positions
        return combined
    }

    private static let unmodelledBlock = -1

    /// The block a `content_block_start` event opens, or nil for a type that is not modelled.
    private static func startingBlock(for delta: Delta) -> Anthropic.Content.ContentType? {
        switch delta.type {
        case "text":
            return .text(.init(text: delta.text ?? ""))
        case "tool_use":
            guard let id = delta.id, let name = delta.name else { return nil }
            // This is kind of a hack, the api returns an empty json object for the "input" key, but then returns a string for "partial_json", so we ignore the "input" key when streaming.
            return .toolUse(.init(id: id, name: name, input: ""))
        case "thinking":
            return .thinking(.init(thinking: delta.thinking ?? "", signature: delta.signature))
        case "redacted_thinking":
            return delta.data.map { .redactedThinking(.init(data: $0)) }
        default:
            return nil
        }
    }
}

public enum MessageRequestError: Error {
    case failedToDecodeFunctionArguments
    case missingRequiredFunctionArguments
}
