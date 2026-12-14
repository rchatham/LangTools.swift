//
//  Fixtures.swift
//  ClaudeAgentTests
//
//  Stream-json output in the shape the CLI writes it, one message per line.
//

import Foundation

enum Fixtures {
    static let sessionID = "8f1c2a4e-5b6d-4c3e-9a1b-0d2e3f4a5b6c"

    static let initLine = #"{"type":"system","subtype":"init","session_id":"8f1c2a4e-5b6d-4c3e-9a1b-0d2e3f4a5b6c","uuid":"u-1","apiKeySource":"ANTHROPIC_API_KEY","claude_code_version":"2.1.0","cwd":"/tmp/work","tools":["Read","Bash"],"mcp_servers":[{"name":"docs","status":"connected"}],"model":"claude-sonnet-4-6","permissionMode":"default","slash_commands":[],"output_style":"default","skills":[],"plugins":[]}"#

    static let assistantToolUseLine = #"{"type":"assistant","uuid":"u-2","session_id":"8f1c2a4e-5b6d-4c3e-9a1b-0d2e3f4a5b6c","parent_tool_use_id":null,"message":{"id":"msg_1","type":"message","role":"assistant","model":"claude-sonnet-4-6","content":[{"type":"thinking","thinking":""},{"type":"text","text":"Let me look."},{"type":"tool_use","id":"toolu_1","name":"Read","input":{"file_path":"/tmp/work/README.md"}}],"stop_reason":"tool_use","usage":{"input_tokens":10,"output_tokens":5}}}"#

    static let toolResultLine = #"{"type":"user","uuid":"u-3","session_id":"8f1c2a4e-5b6d-4c3e-9a1b-0d2e3f4a5b6c","parent_tool_use_id":null,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":[{"type":"text","text":"Hello"}],"is_error":false}]}}"#

    static let textDeltaLine = #"{"type":"stream_event","uuid":"u-4","session_id":"8f1c2a4e-5b6d-4c3e-9a1b-0d2e3f4a5b6c","parent_tool_use_id":null,"event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"The README"}}}"#

    static let retryLine = #"{"type":"system","subtype":"api_retry","session_id":"8f1c2a4e-5b6d-4c3e-9a1b-0d2e3f4a5b6c","uuid":"u-5","attempt":1,"max_retries":10,"retry_delay_ms":500,"error_status":529,"error":"overloaded"}"#

    static let assistantTextLine = #"{"type":"assistant","uuid":"u-6","session_id":"8f1c2a4e-5b6d-4c3e-9a1b-0d2e3f4a5b6c","parent_tool_use_id":null,"message":{"id":"msg_2","type":"message","role":"assistant","model":"claude-sonnet-4-6","content":[{"type":"text","text":"The README says hello."}],"stop_reason":"end_turn","usage":{"input_tokens":20,"output_tokens":7}}}"#

    static let successLine = #"{"type":"result","subtype":"success","uuid":"u-7","session_id":"8f1c2a4e-5b6d-4c3e-9a1b-0d2e3f4a5b6c","duration_ms":2400,"duration_api_ms":2100,"is_error":false,"num_turns":2,"result":"The README says hello.","stop_reason":"end_turn","total_cost_usd":0.0123,"usage":{"input_tokens":30,"output_tokens":12},"modelUsage":{},"permission_denials":[],"structured_output":{"answer":"hello"}}"#

    static let maxTurnsLine = #"{"type":"result","subtype":"error_max_turns","uuid":"u-8","session_id":"8f1c2a4e-5b6d-4c3e-9a1b-0d2e3f4a5b6c","duration_ms":900,"duration_api_ms":800,"is_error":true,"num_turns":1,"stop_reason":null,"total_cost_usd":0.002,"usage":{},"modelUsage":{},"permission_denials":[],"errors":["Reached maximum number of turns (1)"]}"#

    static let unknownLine = #"{"type":"system","subtype":"compact_boundary","session_id":"8f1c2a4e-5b6d-4c3e-9a1b-0d2e3f4a5b6c","uuid":"u-9"}"#

    /// A whole successful run.
    static var successfulRun: String {
        [initLine, assistantToolUseLine, toolResultLine, textDeltaLine, retryLine, assistantTextLine, successLine]
            .joined(separator: "\n") + "\n"
    }
}
