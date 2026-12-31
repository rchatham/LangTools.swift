//
//  ThinkingAndStopReasonTests.swift
//  AnthropicTests
//
//  Coverage for models whose extended thinking is always on (claude-opus-5-6,
//  claude-sonnet-5-6, claude-fable-5-2): thinking blocks in complete and streamed
//  responses, their replay alongside tool results, and the newer stop reasons.
//

import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LangTools
@testable import TestUtils
@testable import Anthropic

final class ThinkingAndStopReasonTests: XCTestCase {
    private typealias Block = Anthropic.Content.ContentType

    private let signature = "EuYBCkQYAiJAsig/abc+123=="
    private let thinkingText = "The user wants the weather. I should call the tool."
    private let weatherArguments = #"{"location": "San Francisco, CA", "unit": "fahrenheit"}"#

    private var api: Anthropic!

    override func setUp() {
        super.setUp()
        URLProtocol.registerClass(MockURLProtocol.self)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        api = Anthropic(apiKey: "").configure(testURLSessionConfiguration: config)
    }

    override func tearDown() {
        MockURLProtocol.resetHandlers()
        URLProtocol.unregisterClass(MockURLProtocol.self)
        super.tearDown()
    }

    // MARK: - Bug 1: thinking blocks in a complete response

    func testCompleteResponseWithThinkingBlocksDecodes() throws {
        let data = try XCTUnwrap(getData(filename: "message_response_with_thinking"))
        let response = try JSONDecoder().decode(Anthropic.MessageResponse.self, from: data)

        let blocks = try XCTUnwrap(response.messageInfo?.content.array, "The message must decode, not just its envelope")
        XCTAssertEqual(blocks.map(\.type), ["thinking", "redacted_thinking", "text", "tool_use"])
        guard case .thinking(let thinking) = blocks[0], case .redactedThinking(let redacted) = blocks[1] else {
            return XCTFail("Expected thinking and redacted_thinking blocks, got \(blocks)")
        }
        XCTAssertEqual(thinking.thinking, thinkingText)
        XCTAssertEqual(thinking.signature, signature)
        XCTAssertEqual(redacted.data, "EmwKAhgBEgy3va3pzix/LafPsn4aDFIT2Xlxh0L5L8rLVyIw")
        XCTAssertEqual(response.messageInfo?.stop_reason, .tool_use)
    }

    func testTextAndToolAccessorsIgnoreThinkingBlocks() throws {
        let data = try XCTUnwrap(getData(filename: "message_response_with_thinking"))
        let response = try JSONDecoder().decode(Anthropic.MessageResponse.self, from: data)

        XCTAssertEqual(response.message?.content.string, "Let me check the weather.")
        XCTAssertEqual(response.message?.content.text, "Let me check the weather.")
        XCTAssertEqual(response.jsonContent, "Let me check the weather.")
        XCTAssertEqual(response.message?.tool_selection?.map(\.name), ["get_weather"])
    }

    func testThinkingBlocksRoundTripUnmodified() throws {
        let data = try XCTUnwrap(getData(filename: "message_response_with_thinking"))
        let response = try JSONDecoder().decode(Anthropic.MessageResponse.self, from: data)
        let message = try XCTUnwrap(response.message)

        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])
        XCTAssertEqual(encoded["content"] as? NSArray, original["content"] as? NSArray)
    }

    func testUnknownBlockTypeIsPreservedAsRawJSONInsteadOfFailingTheResponse() throws {
        let source = #"{"id":"msg_1","type":"message","role":"assistant","model":"claude-opus-5-6","stop_reason":"end_turn","stop_sequence":null,"usage":{"input_tokens":1,"output_tokens":2},"content":[{"type":"future_block","payload":{"n":1,"items":["a",true,null]}},{"type":"text","text":"Hello"}]}"#
        let response = try JSONDecoder().decode(Anthropic.MessageResponse.self, from: Data(source.utf8))

        let blocks = try XCTUnwrap(response.messageInfo?.content.array)
        XCTAssertEqual(blocks.map(\.type), ["future_block", "text"])
        XCTAssertNil(blocks[0].textContentType, "An unknown block must never be mistaken for text")
        XCTAssertEqual(response.message?.content.string, "Hello")

        let reencoded = try JSONDecoder().decode(JSON.self, from: JSONEncoder().encode(blocks[0]))
        XCTAssertEqual(reencoded, try JSON(string: #"{"type":"future_block","payload":{"n":1,"items":["a",true,null]}}"#))
    }

    // MARK: - Bug 2: streamed thinking, text and tool-use blocks

    func testStreamDeltaDecodesThinkingAndSignatureEvents() throws {
        let start = try event(#"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#)
        XCTAssertEqual(start.stream?.delta?.type, "thinking")
        XCTAssertEqual(start.stream?.delta?.thinking, "")

        let thinking = try event(#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Let me think"}}"#)
        XCTAssertEqual(thinking.stream?.index, 0)
        XCTAssertEqual(thinking.stream?.delta?.type, "thinking_delta")
        XCTAssertEqual(thinking.stream?.delta?.thinking, "Let me think")
        XCTAssertNil(thinking.stream?.delta?.text, "Thinking must not surface as user-visible text")
        XCTAssertNil(thinking.stream?.delta?.content)

        let signed = try event(#"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig=="}}"#)
        XCTAssertEqual(signed.stream?.delta?.type, "signature_delta")
        XCTAssertEqual(signed.stream?.delta?.signature, "sig==")
        XCTAssertNil(signed.stream?.delta?.content)
    }

    func testCombiningThinkingTextAndToolUseStreamKeepsBlocksWhole() throws {
        let combined = try combinedThinkingStream()

        let blocks = try XCTUnwrap(combined.messageInfo?.content.array)
        XCTAssertEqual(blocks.map(\.type), ["thinking", "text", "tool_use"], "One block per stream index")

        let texts = blocks.compactMap { $0.textContentType?.text }
        XCTAssertEqual(texts, ["Okay, let's check the weather for San Francisco, CA:"], "Text deltas must accumulate into one block")

        let tools = try XCTUnwrap(combined.message?.tool_selection)
        XCTAssertEqual(tools.count, 1)
        XCTAssertEqual(tools[0].id, "toolu_01T1x1fJ34qAmk2tNTrN7Up6")
        XCTAssertEqual(tools[0].name, "get_weather")
        XCTAssertEqual(tools[0].arguments, #"{"location": "San Francisco, CA", "unit": "fahrenheit"}"#)
        XCTAssertEqual(try JSON(string: tools[0].arguments), try JSON(string: weatherArguments))

        guard case .thinking(let thinking) = blocks[0] else { return XCTFail("Expected the thinking block first") }
        XCTAssertEqual(thinking.thinking, thinkingText)
        XCTAssertEqual(thinking.signature, signature)
        XCTAssertEqual(combined.messageInfo?.stop_reason, .tool_use)
    }

    /// With no text block between them, the tool_use block's stream index (1) used to be
    /// read as an array position past the end, and every `input_json_delta` was dropped.
    func testToolUseDirectlyAfterThinkingKeepsItsArguments() throws {
        let events = [
            #"{"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"claude-opus-5-6","content":[],"stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":1,"output_tokens":0}}}"#,
            #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Call the tool."}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig=="}}"#,
            #"{"type":"content_block_stop","index":0}"#,
            #"{"type":"content_block_start","index":1,"content_block":{"type":"redacted_thinking","data":"opaque=="}}"#,
            #"{"type":"content_block_stop","index":1}"#,
            #"{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_1","name":"lookup","input":{}}}"#,
            #"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"query\":"}}"#,
            #"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":" \"swift\"}"}}"#,
            #"{"type":"content_block_stop","index":2}"#,
            #"{"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"output_tokens":9}}"#,
        ]
        let combined = try events.reduce(Anthropic.MessageResponse.empty) { $0.combining(with: try event($1)) }

        XCTAssertEqual(combined.message?.tool_selection?.map(\.arguments), [#"{"query": "swift"}"#])
        let blocks = try XCTUnwrap(combined.messageInfo?.content.array)
        XCTAssertEqual(blocks.map(\.type), ["thinking", "redacted_thinking", "tool_use"])
        guard case .thinking(let thinking) = blocks[0], case .redactedThinking(let redacted) = blocks[1] else {
            return XCTFail("Expected thinking blocks, got \(blocks)")
        }
        XCTAssertEqual(thinking.thinking, "Call the tool.")
        XCTAssertEqual(thinking.signature, "sig==")
        XCTAssertEqual(redacted.data, "opaque==")
    }

    /// A block type this SDK does not model still occupies its stream index.
    func testUnmodelledStreamBlockDoesNotShiftLaterBlocks() throws {
        let events = [
            #"{"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"claude-opus-5-6","content":[],"stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":1,"output_tokens":0}}}"#,
            #"{"type":"content_block_start","index":0,"content_block":{"type":"future_block","payload":"x"}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"future_delta","payload":"y"}}"#,
            #"{"type":"content_block_stop","index":0}"#,
            #"{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#,
            #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hel"}}"#,
            #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"lo"}}"#,
        ]
        let combined = try events.reduce(Anthropic.MessageResponse.empty) { $0.combining(with: try event($1)) }
        XCTAssertEqual(combined.messageInfo?.content.array?.compactMap { $0.textContentType?.text }, ["Hello"])
    }

    /// Anthropic requires the thinking block and its signature to come back unmodified,
    /// ahead of the tool_use block, when the assistant turn is replayed with tool results.
    func testToolResultRequestReplaysThinkingBlockWithSignature() async throws {
        MockURLProtocol.setHandler(for: Anthropic.MessageRequest.endpoint) { _ in
            (.success(try self.getData(filename: "message_stream_thinking_tool_use_response", fileExtension: "txt")!), 200)
        }
        let followUp = FollowUpBody()
        let tools: [Anthropic.Tool] = [.init(
            name: "get_weather",
            description: "Get the current weather",
            tool_schema: .init(
                properties: [
                    "location": .init(type: "string", description: "The city and state"),
                    "unit": .init(type: "string", enumValues: ["celsius", "fahrenheit"], description: "The unit")
                ],
                required: ["location", "unit"]),
            callback: { _ in
                MockURLProtocol.setHandler(for: Anthropic.MessageRequest.endpoint) { request in
                    followUp.set(request.bodyData ?? request.httpBody)
                    return (.success(try self.getData(filename: "message_stream_response", fileExtension: "txt")!), 200)
                }
                return "27"
            })]
        let request = Anthropic.MessageRequest(model: .claude46Sonnet, messages: [.init(role: .user, content: "Weather?")], stream: true, tools: tools)
        var text = ""
        for try await response in api.stream(request: request) {
            text += response.stream?.delta?.text ?? ""
        }
        XCTAssertEqual(text, "Okay, let's check the weather for San Francisco, CA:Hello!")

        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(followUp.value, "The tool result request was not sent")) as? [String: Any])
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["user", "assistant", "user"])
        let assistant = try XCTUnwrap(messages[1]["content"] as? [[String: Any]])
        XCTAssertEqual(assistant.map { $0["type"] as? String }, ["thinking", "text", "tool_use"])
        guard assistant.count == 3 else { return }
        XCTAssertEqual(assistant[0]["thinking"] as? String, thinkingText)
        XCTAssertEqual(assistant[0]["signature"] as? String, signature)
        XCTAssertEqual(assistant[2]["input"] as? [String: String], ["location": "San Francisco, CA", "unit": "fahrenheit"])
        let results = try XCTUnwrap(messages[2]["content"] as? [[String: Any]])
        XCTAssertEqual(results.map { $0["tool_use_id"] as? String }, ["toolu_01T1x1fJ34qAmk2tNTrN7Up6"])
    }

    // MARK: - Bug 3: stop reasons

    func testRefusalAndPauseTurnStopReasonsDecode() throws {
        let refusal = try event(completeResponse(stopReason: "refusal", content: "[]"))
        XCTAssertNotNil(refusal.messageInfo, "A refusal must still decode as a message")
        XCTAssertEqual(refusal.messageInfo?.stop_reason, .refusal)
        XCTAssertTrue(refusal.isRefusal)

        let paused = try event(completeResponse(stopReason: "pause_turn", content: #"[{"type":"text","text":"Working"}]"#))
        XCTAssertEqual(paused.messageInfo?.stop_reason, .pause_turn)
        XCTAssertFalse(paused.isRefusal)
        XCTAssertEqual(paused.message?.content.string, "Working")
    }

    func testUnknownStopReasonDoesNotBreakDecoding() throws {
        let response = try event(completeResponse(stopReason: "some_future_reason", content: #"[{"type":"text","text":"Hi"}]"#))
        XCTAssertEqual(response.messageInfo?.stop_reason, .unknown("some_future_reason"))
        XCTAssertEqual(response.messageInfo?.stop_reason?.rawValue, "some_future_reason")
        XCTAssertEqual(response.message?.content.string, "Hi")
        XCTAssertFalse(response.isRefusal)

        let reencoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(response)) as? [String: Any])
        XCTAssertEqual(reencoded["stop_reason"] as? String, "some_future_reason")
    }

    func testStreamedRefusalStopReasonDecodesAndCombines() throws {
        let delta = try event(#"{"type":"message_delta","delta":{"stop_reason":"refusal","stop_sequence":null},"usage":{"output_tokens":4}}"#)
        XCTAssertEqual(delta.stream?.delta?.stop_reason, .refusal)
        XCTAssertTrue(delta.isRefusal)

        let start = try event(#"{"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"claude-opus-5-6","content":[],"stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":1,"output_tokens":0}}}"#)
        XCTAssertFalse(start.isRefusal)
        let combined = start.combining(with: delta)
        XCTAssertEqual(combined.messageInfo?.stop_reason, .refusal)
        XCTAssertTrue(combined.isRefusal)

        let future = try event(#"{"type":"message_delta","delta":{"stop_reason":"some_future_reason"},"usage":{"output_tokens":4}}"#)
        XCTAssertEqual(future.stream?.delta?.stop_reason, .unknown("some_future_reason"))
    }

    // MARK: - Helpers

    private func event(_ source: String) throws -> Anthropic.MessageResponse {
        try JSONDecoder().decode(Anthropic.MessageResponse.self, from: Data(source.utf8))
    }

    private func completeResponse(stopReason: String, content: String) -> String {
        #"{"id":"msg_1","type":"message","role":"assistant","model":"claude-opus-5-6","stop_reason":"\#(stopReason)","stop_sequence":null,"usage":{"input_tokens":3,"output_tokens":4},"content":\#(content)}"#
    }

    /// Folds the fixture's SSE events the way `LangTools.stream` does.
    private func combinedThinkingStream() throws -> Anthropic.MessageResponse {
        let data = try XCTUnwrap(getData(filename: "message_stream_thinking_tool_use_response", fileExtension: "txt"))
        var combined = Anthropic.MessageResponse.empty
        for line in data.string.split(separator: "\n") where line.hasPrefix("data:") {
            combined = combined.combining(with: try event(String(line.dropFirst(5))))
        }
        return combined
    }
}

/// The body of the request sent after a tool call, captured on URLSession's loader thread.
private final class FollowUpBody: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    var value: Data? { lock.lock(); defer { lock.unlock() }; return data }
    func set(_ data: Data?) { lock.lock(); defer { lock.unlock() }; self.data = data }
}
