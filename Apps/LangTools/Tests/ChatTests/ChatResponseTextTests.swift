import Anthropic
import LangTools
import XCTest
@testable import Chat

/// What the chat shows for a provider response. A Claude refusal (`stop_reason` of
/// `refusal`) must read as a clear notice, never as an empty reply.
final class ChatResponseTextTests: XCTestCase {
    private let notice = "Claude declined to respond to this request."

    func testCompleteRefusalWithNoContentShowsNotice() throws {
        var text = ChatResponseText()
        XCTAssertEqual(text.text(for: try response(complete(stopReason: "refusal", content: "[]"))), notice)
    }

    func testCompleteRefusalKeepsPartialTextAheadOfNotice() throws {
        var text = ChatResponseText()
        let refusal = try response(complete(stopReason: "refusal", content: #"[{"type":"thinking","thinking":"hm","signature":"s"},{"type":"text","text":"I started to answer"}]"#))
        XCTAssertEqual(text.text(for: refusal), "I started to answer\n\n" + notice)
    }

    func testStreamedRefusalAppendsNoticeOnceAfterStreamedText() throws {
        let events = [
            #"{"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"claude-opus-5-6","content":[],"stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":1,"output_tokens":0}}}"#,
            #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Hidden reasoning"}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig=="}}"#,
            #"{"type":"content_block_stop","index":0}"#,
            #"{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#,
            #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"I started"}}"#,
            #"{"type":"content_block_stop","index":1}"#,
            #"{"type":"message_delta","delta":{"stop_reason":"refusal","stop_sequence":null},"usage":{"output_tokens":4}}"#,
            #"{"type":"message_stop"}"#,
        ]
        var text = ChatResponseText()
        let shown = try events.compactMap { text.text(for: try response($0)) }.joined()
        XCTAssertEqual(shown, "I started\n\n" + notice, "Thinking stays hidden; the notice follows the text once")
    }

    func testStreamedRefusalWithNoTextShowsOnlyNotice() throws {
        let events = [
            #"{"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"claude-opus-5-6","content":[],"stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":1,"output_tokens":0}}}"#,
            #"{"type":"message_delta","delta":{"stop_reason":"refusal","stop_sequence":null},"usage":{"output_tokens":0}}"#,
            #"{"type":"message_stop"}"#,
        ]
        var text = ChatResponseText()
        XCTAssertEqual(try events.compactMap { text.text(for: try response($0)) }.joined(), notice)
    }

    func testOrdinaryResponsesAreUnchanged() throws {
        var text = ChatResponseText()
        let reply = try response(complete(stopReason: "end_turn", content: #"[{"type":"thinking","thinking":"hm","signature":"s"},{"type":"text","text":"Hello"}]"#))
        XCTAssertEqual(text.text(for: reply), "Hello")
        let delta = try response(#"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":" there"}}"#)
        XCTAssertEqual(text.text(for: delta), " there")
    }

    private func response(_ source: String) throws -> Anthropic.MessageResponse {
        try JSONDecoder().decode(Anthropic.MessageResponse.self, from: Data(source.utf8))
    }

    private func complete(stopReason: String, content: String) -> String {
        #"{"id":"msg_1","type":"message","role":"assistant","model":"claude-opus-5-6","stop_reason":"\#(stopReason)","stop_sequence":null,"usage":{"input_tokens":3,"output_tokens":4},"content":\#(content)}"#
    }
}
