# ClaudeAgent

Runs the `claude` CLI headless from Swift and streams what the agent does as typed events. It is the bridge Anthropic documents for languages without an Agent SDK: one `claude -p --output-format stream-json` process per run, with the prompt on stdin and one JSON message per line on stdout.

This is a first version for review. It runs on macOS and Linux, where `Process` exists; the event and option types build everywhere.

## Usage

```swift
import ClaudeAgent

let client = try ClaudeAgentClient(timeout: 300)   // finds `claude` on PATH
let options = ClaudeAgentOptions(
    model: "claude-sonnet-4-6",
    maxTurns: 8,
    allowedTools: ["Read", "Grep", "Glob"],
    includePartialMessages: true
)

for try await event in client.stream(prompt: "Summarize this repository.", options: options) {
    switch event {
    case .systemInit(let info): print("session", info.sessionID)
    case .textDelta(let text, _): print(text, terminator: "")
    case .assistant(let message): for case .toolUse(_, let name, _) in message.content { print("\n[\(name)]") }
    case .result(let result): print("\ndone:", result.subtype, result.totalCostUSD ?? 0)
    default: break
    }
}
```

`perform(prompt:options:)` runs to the end and returns the session id, the text of each top-level assistant message and the final result. An error result such as `error_max_turns` is returned, not thrown; `ClaudeAgentError` covers the CLI failing to start, exiting early or timing out. Pass a result's `sessionID` as `resumeSessionID` to continue the conversation.

Cancelling the task that reads the stream stops the process: SIGINT first, then SIGTERM after `terminationGracePeriod`.

## Authentication

Runs default to `--bare`, which skips hooks, CLAUDE.md, plugins and MCP discovery and accepts only an API key (or Bedrock, Vertex or Foundry credentials). `ClaudeAgentEnvironment.make` copies an allowlist of the host's environment and never copies `CLAUDE_CODE_OAUTH_TOKEN` or `ANTHROPIC_AUTH_TOKEN`, so a shipped app can't run on someone's claude.ai subscription by accident. Pass `apiKey:` to use a key your app stores.

Apps built on this should describe it as "Claude Agent" or "Powered by Claude", not as Claude Code, and are covered by Anthropic's Commercial Terms.

## Running an AgentSpec on Claude Agent

`AgentRuntimeProviders` adds `ClaudeAgentBackend`, so an `AgentSpec` can run on this client instead of LangTools' own loop. `AgentBackendRegistry.builtIn` and `langtools-agent` include it, and a spec selects it with `"backend": "claude-agent"` (`AgentBackendID.claudeAgent`):

```json
{ "name": "Coder", "instructions": "Keep changes small.", "provider": "anthropic", "model": "claude-sonnet-4-6",
  "version": 2, "backend": "claude-agent", "tools": ["Read", "Edit", "Bash"],
  "messages": [{ "role": "user", "content": "Make the failing test pass." }] }
```

```swift
let backend = ClaudeAgentBackend(workingDirectory: repoURL, options: ClaudeAgentOptions(permissionMode: .acceptEdits, maxTurns: 20))
let runner = AgentRunner(providers: .builtIn, backends: AgentBackendRegistry([backend]))
let result = await runner.run(spec)   // same AgentRunResult and events as any other spec
```

The spec's `instructions` and system messages are appended to Claude Agent's system prompt, `tools` are Claude Agent tool names passed as `--allowedTools`, `responseSchema` becomes `--json-schema`, and `baseURL` becomes `ANTHROPIC_BASE_URL`. Tool calls and results arrive as `toolCalled`, `toolCompleted` and `error` events. Delegates aren't supported, and `provider` must be `anthropic`. The CLI gets the runner's Anthropic key from its `AgentCredentials`; without one it uses `ANTHROPIC_API_KEY` or the Bedrock, Vertex AI or Foundry settings in the backend's environment. A failed run throws `ClaudeAgentError.runFailed` with the CLI's error messages.

## What it doesn't do yet

- Answer permission prompts from Swift. For now use `allowedTools`, `permissionMode`, or an MCP tool passed as `permissionPromptTool`.
- Keep one process open for a multi-turn session over `--input-format stream-json`. Each run is one process; resume continues a session.
