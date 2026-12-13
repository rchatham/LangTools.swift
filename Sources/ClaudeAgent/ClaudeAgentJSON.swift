//
//  ClaudeAgentJSON.swift
//  ClaudeAgent
//
//  A small JSON value for the parts of the CLI's messages that are free-form,
//  such as a tool call's input or a structured result.
//

import Foundation

public enum ClaudeAgentJSON: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([ClaudeAgentJSON])
    case object([String: ClaudeAgentJSON])

    public subscript(key: String) -> ClaudeAgentJSON? {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var doubleValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        if case .number(let value) = self { return Int(exactly: value.rounded()) }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var arrayValue: [ClaudeAgentJSON]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: ClaudeAgentJSON]? {
        if case .object(let value) = self { return value }
        return nil
    }
}

extension ClaudeAgentJSON: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([ClaudeAgentJSON].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: ClaudeAgentJSON].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}
