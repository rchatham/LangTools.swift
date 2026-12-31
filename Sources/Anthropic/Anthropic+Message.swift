import Foundation
import LangTools

extension Anthropic {
    public struct Message: Codable, LangToolsMessage, LangToolsToolMessage {

        public let role: Role
        public let content: Content

        public static func messages(for tool_results: [Content.ContentType.ToolResult]) -> [Anthropic.Message] {
            return [.init(role: .user, content: .array(tool_results.map{.toolResult($0)}))]
        }

        public init(tool_selection: [Content.ContentType.ToolUse]) {
            role = .assistant
            content = .array(tool_selection.map{.toolUse($0)})
        }

        public var tool_selection: [Content.ContentType.ToolUse]? {
            return content.tool_selection
        }

        /// The assistant turn sent back ahead of tool results. A turn that carries thinking
        /// blocks is replayed whole, minus tool calls that have no result: Anthropic requires
        /// each `thinking` block and its `signature` to come back unmodified and in place.
        public func toolReplayMessage(for tool_selection: [Content.ContentType.ToolUse]) -> Anthropic.Message {
            guard case .array(let blocks) = content, blocks.contains(where: { $0.isThinking }) else {
                return .init(tool_selection: tool_selection)
            }
            let answered = Set(tool_selection.compactMap(\.id))
            return .init(role: .assistant, content: .array(blocks.filter { block in
                switch block {
                case .toolUse(let toolUse): return toolUse.id.map(answered.contains) ?? false
                case .text(let text): return !text.text.isEmpty  // Anthropic rejects empty text blocks.
                default: return true
                }
            }))
        }

        public init(role: Role, content: String) {
            self.role = role
            self.content = Content.string(content)
        }

        public init(role: Role, content: Content) {
            self.role = role
            self.content = content
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            role = try container.decode(Role.self, forKey: .role)
            content = try container.decode(Content.self, forKey: .content)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(role.rawValue, forKey: .role)
            switch content {
            case .string(let text):
                try container.encode(text, forKey: .content)
            case .array(let blocks):
                try container.encode(blocks, forKey: .content)
            }
        }

        enum CodingKeys: String, CodingKey {
            case role, content
        }
    }

    public enum Role: String, Codable, LangToolsRole {
        case user, assistant

        public init(_ role: any LangToolsRole) {
            self = role.isUser ? .user : .assistant
        }

        public var isAssistant: Bool { self == .assistant }
        public var isUser: Bool { self == .user }
        public var isSystem: Bool { false }
        public var isTool: Bool { false }
    }

    public enum Content: Codable, LangToolsContent {
        case string(String)
        case array([ContentType])

        public init(string: String) {
            self = .string(string)
        }

        public init(_ content: any LangToolsContent) {
            if let native = content as? Content {
                // Keep native blocks (tool use, thinking) that have no generic counterpart.
                self = native
            } else if let string = content.string {
                self = .string(string)
            } else if let array = content.array {
                self = .array(array.compactMap { try? ContentType($0) })
            } else {
                // e.g. an OpenAI assistant turn that only carried tool calls (`.null` content).
                self = .string("")
            }
        }

        var isEmpty: Bool {
            switch self {
            case .string(let str): return str.isEmpty
            case .array(let arr): return arr.isEmpty
            }
        }

        public var description: String {
            switch self {
            case .string(let str): return "text: \(str)"
            case .array(let arry): return "content: \(arry)"
            }
        }

        public var string: String? {
            if case .string(let str) = self { return str } else { return array?.first(where: { $0.textContent != nil })?.textContent?.text }
        }

        public var array: [ContentType]? {
            if case .array(let arr) = self { return arr } else { return nil }
        }

        public var tool_selection: [ContentType.ToolUse]? {
            if case .array(let arr) = self {
                let arr = arr.compactMap { $0.toolUse }
                return arr.isEmpty ? nil : arr
            } else { return nil }
        }

        public enum ContentType: Codable, CustomStringConvertible, LangToolsContentType {
            case text(TextContent)
            case image(ImageContent)
            case toolUse(ToolUse)
            case toolResult(ToolResult)
            /// The model's reasoning. Send it back unmodified when replaying the turn.
            case thinking(ThinkingContent)
            /// Reasoning withheld by safety systems, as an opaque payload to send back unmodified.
            case redactedThinking(RedactedThinkingContent)
            /// A block type this SDK does not model. Its JSON is kept and re-encoded unchanged.
            case unknown(JSON)

            public init(_ contentType: any LangToolsContentType) throws {
                if let native = contentType as? ContentType {
                    self = native
                } else if let text = contentType.textContentType {
                    self = .text(try .init(text))
                } else if let toolResult = contentType.toolResultContentType {
                    self = .toolResult(ToolResult(
                        tool_selection_id: toolResult.tool_selection_id,
                        result: toolResult.result,
                        is_error: toolResult.is_error
                    ))
                } else if let image = contentType.imageContentType {
                    if let anthropicImage = image as? ImageContent {
                        self = .image(anthropicImage)
                    } else if let url = image.imageURL, let converted = ImageContent(imageURL: url) {
                        self = .image(converted)
                    } else {
                        throw LangToolsError.invalidContentType
                    }
                } else {
                    // Anthropic has no audio input; unsupported content is dropped by callers.
                    throw LangToolsError.invalidContentType
                }
            }

            public var description: String {
                switch self {
                case .text(let txt): return "text: \(txt.text)"
                case .image(let img): return "image: \(img.source.media_type?.rawValue ?? img.source.url ?? "unknown")"
                case .toolUse(let toolUse): return "tool use: \(toolUse.name ?? "missing name")"
                case .toolResult(let toolResult): return "tool result: \(toolResult.content.description)"
                case .thinking: return "thinking"
                case .redactedThinking: return "redacted thinking"
                case .unknown: return "unknown: \(type)"
                }
            }

            public var type: String {
                switch self {
                case .image(let img): return img.type
                case .text(let txt): return txt.type
                case .toolUse(let tool): return tool.type
                case .toolResult(let result): return result.type
                case .thinking(let thinking): return thinking.type
                case .redactedThinking(let redacted): return redacted.type
                case .unknown(let json): return json.objectValue?["type"]?.stringValue ?? "unknown"
                }
            }

            public var textContentType: LangToolsTextContentType? { textContent }
            public var imageContentType: LangToolsImageContentType? { imageContent }

            var textContent: TextContent? { if case .text(let text) = self { return text } else { return nil }}
            var imageContent: ImageContent? { if case .image(let img) = self { return img } else { return nil }}
            var toolUse: ToolUse? { if case .toolUse(let toolUse) = self { return toolUse } else { return nil }}
            var toolResult: ToolResult? { if case .toolResult(let toolResult) = self { return toolResult } else { return nil }}
            var isThinking: Bool {
                switch self {
                case .thinking, .redactedThinking: return true
                default: return false
                }
            }

            public init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: TypeCodingKeys.self)
                let type = try container.decode(String.self, forKey: .type)
                switch type {
                case TextContent.contentType:
                    self = .text(try TextContent(from: decoder))
                case ImageContent.contentType:
                    self = .image(try ImageContent(from: decoder))
                case ToolUse.contentType:
                    self = .toolUse(try ToolUse(from: decoder))
                case ToolResult.contentType:
                    self = .toolResult(try ToolResult(from: decoder))
                case ThinkingContent.contentType:
                    self = .thinking(try ThinkingContent(from: decoder))
                case RedactedThinkingContent.contentType:
                    self = .redactedThinking(try RedactedThinkingContent(from: decoder))
                default:
                    // Never guess at a shape: one unmodelled block must not make the whole
                    // response undecodable, and must not be mistaken for text either.
                    self = .unknown(try JSON(from: decoder))
                }
            }

            private enum TypeCodingKeys: String, CodingKey {
                case type
            }

            public func encode(to encoder: Encoder) throws {
                var container = encoder.singleValueContainer()
                switch self {
                case .text(let txt): try container.encode(txt)
                case .image(let img): try container.encode(img)
                case .toolUse(let toolUse): try container.encode(toolUse)
                case .toolResult(let toolResult): try container.encode(toolResult)
                case .thinking(let thinking): try container.encode(thinking)
                case .redactedThinking(let redacted): try container.encode(redacted)
                case .unknown(let json): try container.encode(json)
                }
            }

            public struct ThinkingContent: Codable, Equatable {
                static let contentType = "thinking"

                public let type: String = contentType
                public let thinking: String
                /// Verifies the block when it is sent back. Absent only while a stream is in flight.
                public let signature: String?

                public init(thinking: String, signature: String?) {
                    self.thinking = thinking
                    self.signature = signature
                }

                enum CodingKeys: String, CodingKey {
                    case type, thinking, signature
                }
            }

            public struct RedactedThinkingContent: Codable, Equatable {
                static let contentType = "redacted_thinking"

                public let type: String = contentType
                public let data: String

                public init(data: String) {
                    self.data = data
                }

                enum CodingKeys: String, CodingKey {
                    case type, data
                }
            }

            public struct TextContent: Codable, LangToolsTextContentType {
                static let contentType = "text"

                public let type: String = contentType
                public let text: String
                public init(text: String) {
                    self.text = text
                }

                enum CodingKeys: String, CodingKey {
                    case type, text
                }
            }

            public struct ImageContent: Codable, LangToolsImageContentType {
                static let contentType = "image"

                public let type: String = contentType
                public let source: ImageSource
                public init(source: ImageSource) {
                    self.source = source
                }

                enum CodingKeys: String, CodingKey {
                    case type, source
                }

                /// Builds an image from a remote `http(s)` URL or a base64 `data:` URL,
                /// e.g. one taken from an OpenAI `image_url` part.
                public init?(imageURL: String) {
                    if imageURL.hasPrefix("data:") {
                        // data:<media type>;base64,<payload>
                        let body = imageURL.dropFirst("data:".count)
                        guard let comma = body.firstIndex(of: ",") else { return nil }
                        let header = body[..<comma].split(separator: ";").map { $0.lowercased() }
                        guard header.count == 2, header[1] == "base64",
                              let mediaType = ImageSource.MediaType(rawValue: header[0] == "image/jpg" ? "image/jpeg" : header[0])
                        else { return nil }
                        self.init(source: .init(data: String(body[body.index(after: comma)...]), media_type: mediaType))
                    } else if imageURL.hasPrefix("https://") || imageURL.hasPrefix("http://") {
                        self.init(source: .init(url: imageURL))
                    } else {
                        return nil
                    }
                }

                public var imageURL: String? {
                    if let url = source.url { return url }
                    guard let data = source.data, let mediaType = source.media_type else { return nil }
                    return "data:\(mediaType.rawValue);base64,\(data)"
                }

                public struct ImageSource: Codable {
                    /// `"base64"` (with `media_type` and `data`) or `"url"` (with `url`).
                    public let type: String
                    public let media_type: MediaType?
                    public let data: String?
                    public let url: String?

                    public init(data: String, media_type: MediaType) {
                        self.type = "base64"
                        self.media_type = media_type
                        self.data = data
                        self.url = nil
                    }

                    public init(url: String) {
                        self.type = "url"
                        self.media_type = nil
                        self.data = nil
                        self.url = url
                    }

                    public enum MediaType: String, Codable {
                        case jpeg = "image/jpeg", png = "image/png", gif = "image/gif", webp = "image/webp"
                    }

                    enum CodingKeys: String, CodingKey {
                        case type, media_type, data, url
                    }
                }
            }

            public struct ToolUse: Codable, LangToolsContentType, LangToolsToolSelection {
                static let contentType = "tool_use"

                public let type: String = contentType
                public let id: String?
                public let name: String?
                private let inputString: String?
                private let decodedInputJSON: JSON?

                /// Parsed input, evaluated on demand for string-backed streaming arguments.
                public var inputJSON: JSON? {
                    if let decodedInputJSON { return decodedInputJSON }
                    return inputString.flatMap { try? JSON(string: $0) }
                }

                public var input: String { inputString ?? decodedInputJSON?.jsonString ?? "" }
                public var arguments: String { input }

                public init(_ contentType: any LangToolsContentType) throws {
                    throw LangToolsError.invalidContentType
                }

                public init(id: String?, name: String?, input: String) {
                    self.id = id
                    self.name = name
                    self.inputString = input
                    self.decodedInputJSON = nil
                }

                enum CodingKeys: String, CodingKey {
                    case type, id, name, input
                }

                public init(from decoder: any Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    self.id = try container.decodeIfPresent(String.self, forKey: .id)
                    self.name = try container.decodeIfPresent(String.self, forKey: .name)
                    // Object probing is an optimization, not a restriction on valid JSON input.
                    if let inputObject = try? container.decode([String: JSON].self, forKey: .input) {
                        self.decodedInputJSON = .object(inputObject)
                    } else {
                        self.decodedInputJSON = try container.decodeIfPresent(JSON.self, forKey: .input)
                    }
                    self.inputString = nil
                }

                public func encode(to encoder: any Encoder) throws {
                    var container = encoder.container(keyedBy: CodingKeys.self)
                    try container.encode(type, forKey: .type)
                    try container.encodeIfPresent(id, forKey: .id)
                    try container.encodeIfPresent(name, forKey: .name)
                    if let decodedInputJSON {
                        try container.encode(decodedInputJSON, forKey: .input)
                    } else if let inputString, !inputString.isEmpty {
                        try container.encode(try JSON(string: inputString), forKey: .input)
                    }
                }
            }

            public struct ToolResult: Codable, LangToolsToolResultContentType {
                static let contentType = "tool_result"

                public let type: String = contentType
                public let tool_use_id: String
                public let is_error: Bool
                public let content: Content // Cannot be toolUse or toolResult ContentType

                public var tool_selection_id: String { tool_use_id }
                public var result: String { content.string ?? "" }
                public init(tool_selection_id: String, result: String, is_error: Bool = false) {
                    tool_use_id = tool_selection_id
                    content = .string(result)
                    self.is_error = is_error
                }

                public init(_ contentType: any LangToolsContentType) throws {
                    if let toolResult = contentType.toolResultContentType {
                        tool_use_id = toolResult.tool_selection_id
                        content = .string(toolResult.result)
                        is_error = toolResult.is_error
                    } else {
                        throw LangToolsError.invalidContentType
                    }
                }

                enum CodingKeys: String, CodingKey {
                    case type, tool_use_id, is_error, content
                }
            }
        }
        
        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let str = try? container.decode(String.self) { self = .string(str) }
            else if let arr = try? container.decode([ContentType].self) { self = .array(arr) }
            else { throw DecodingError.typeMismatch(Content.self, DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Unknown content type")) }
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .string(let txt): try container.encode(txt)
            case .array(let array): try container.encode(array)
            }
        }
    }
}
