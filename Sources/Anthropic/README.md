# Anthropic

Swift interface for Anthropic's Claude models, part of the LangTools framework.

## Features

- 🤖 Chat completions with Claude models
- 🔄 Streaming support
- 🛠️ Tool calling and function integration
- 📝 System messages and instructions
- 🔍 Multi-part message content

## Available Models

```swift
// Claude 5.6 - Latest Generation (2026)
.claude56Opus               // "claude-opus-5-6"
.claude56Sonnet             // "claude-sonnet-5-6"

// Claude 5.5 / 5.2 - Active (2026)
.claude55Opus               // "claude-opus-5-5"
.claude55Sonnet             // "claude-sonnet-5-5"
.claude55Haiku              // "claude-haiku-5-5"
.claude52Fable              // "claude-fable-5-2"
.claude52Mythos             // "claude-mythos-5-2"

// Claude 5.1 / 5 - Active (2026)
.claude51Fable              // "claude-fable-5-1"
.claude51Mythos             // "claude-mythos-5-1"
.claude5Opus                // "claude-opus-5"
.claude5Sonnet              // "claude-sonnet-5"
.claude5Fable               // "claude-fable-5"
.claude5Mythos              // "claude-mythos-5"

// Claude 4.7 / 4.8 - Active (2026)
.claude48Opus               // "claude-opus-4-8"
.claude47Opus               // "claude-opus-4-7"

// Claude 4.6 / 4.5 - Active
.claude46Opus               // "claude-opus-4-6"
.claude46Opus_20260205      // "claude-opus-4-6-20260205"
.claude46Sonnet             // "claude-sonnet-4-6"
.claude46Sonnet_20260217    // "claude-sonnet-4-6-20260217"
.claude45Opus_20251101      // "claude-opus-4-5-20251101"
.claude45Haiku_latest       // "claude-haiku-4-5-latest"
.claude45Haiku_20251001     // "claude-haiku-4-5-20251001"

// Deprecated / Retired (kept for Codable round-trip compatibility)
.claude45Sonnet_latest      // "claude-sonnet-4-5-latest" (deprecated)
.claude45Sonnet_20250929    // "claude-sonnet-4-5-20250929" (deprecated)
.claude41Opus_latest        // "claude-opus-4-1-latest" (retired)
.claude41Opus_20250805      // "claude-opus-4-1-20250805" (retired)
.claude4Opus_20250514       // "claude-opus-4-20250514" (retired)
.claude4Sonnet_20250514     // "claude-sonnet-4-20250514" (retired)
.claude3Haiku_20240307      // "claude-3-haiku-20240307" (retired)
.claude37Sonnet_20250219    // "claude-3-7-sonnet-20250219" (retired)
.claude3Opus_latest         // "claude-3-opus-latest" (retired)
.claude3Opus_20240229       // "claude-3-opus-20240229" (retired)
.claude35Sonnet_latest      // "claude-3-5-sonnet-latest" (retired)
.claude35Sonnet_20241022    // "claude-3-5-sonnet-20241022" (retired)
.claude35Sonnet_20240620    // "claude-3-5-sonnet-20240620" (retired)
.claude3Sonnet_20240229     // "claude-3-sonnet-20240229" (retired)
.claude35Haiku_20241022     // "claude-3-5-haiku-20241022" (retired)
```

### Model Characteristics

**Claude 5.5 Opus** (Released September 2026)
- Best for: Long-running agentic coding and knowledge work
- Use when: Working on complex, multi-step development projects that require deep reasoning and sustained context

**Claude 5.5 Sonnet** (Released September 2026)
- Best for: The best combination of speed and intelligence for most workloads
- Use when: Handling sophisticated analytical work, finance, and STEM-related tasks

**Claude 5.5 Haiku** (Released October 2026)
- Best for: High-volume, latency-sensitive tasks such as classification, extraction, and routing
- Use when: Building business applications, chatbots, or services requiring fast responses
- Features: Optimized for speed and cost without sacrificing quality

## Basic Usage

### Initialize Anthropic Client

```swift
let anthropic = Anthropic(apiKey: "your-api-key")
```

### Chat Completions

Basic chat completion with Claude 5.5 Sonnet:
```swift
let request = Anthropic.MessageRequest(
    model: .claude55Sonnet,
    messages: [
        Message(role: .user, content: "Analyze the financial implications of quantum computing on the banking sector.")
    ],
    system: "You are a financial technology analyst specializing in emerging technologies."
)

let response = try await anthropic.perform(request: request)
print(response.message?.content.text ?? "")
```

Using Claude 5 Opus for complex coding tasks:
```swift
let request = Anthropic.MessageRequest(
    model: .claude5Opus,
    messages: [
        Message(role: .user, content: "Refactor this codebase to implement a microservices architecture with proper error handling and monitoring.")
    ],
    system: "You are an expert software architect. Provide detailed implementation plans with code examples."
)

let response = try await anthropic.perform(request: request)
print(response.message?.content.text ?? "")
```

Using Claude 4.5 Haiku for real-time chatbot responses:
```swift
let request = Anthropic.MessageRequest(
    model: .claude45Haiku_latest,
    messages: [
        Message(role: .user, content: "What's the status of my order?")
    ],
    system: "You are a helpful customer service assistant. Provide quick, accurate responses."
)

let response = try await anthropic.perform(request: request)
print(response.message?.content.text ?? "")
```

Streaming chat completion with Claude 5 Opus:
```swift
let request = Anthropic.MessageRequest(
    model: .claude5Opus,
    messages: [
        Message(role: .user, content: "Write a comprehensive technical specification for a distributed system.")
    ],
    stream: true
)

for try await chunk in anthropic.stream(request: request) {
    if let text = chunk.delta?.content {
        print(text, terminator: "")
    }
}
```

### Tool Calling

```swift
let searchTool = Anthropic.Tool(
    name: "search_database",
    description: "Search through scientific papers",
    tool_schema: .init(
        properties: [
            "query": .init(
                type: "string",
                description: "Search query"
            ),
            "limit": .init(
                type: "integer",
                description: "Maximum results to return"
            )
        ],
        required: ["query"]
    ),
    callback: { args in
        guard let query = args["query"]?.stringValue else {
            throw AgentError("Missing query")
        }
        // Implement search logic
        return "Search results for: \(query)"
    }
)

let request = Anthropic.MessageRequest(
    model: .claude55Sonnet,
    messages: [
        Message(role: .user, content: "Find papers about quantum computing.")
    ],
    tools: [searchTool]
)

let response = try await anthropic.perform(request: request)
```

### Multi-Part Messages

Claude supports messages with multiple content parts:

```swift
let message = Message(
    role: .user,
    content: .array([
        .text(TextContent(text: "Analyze this image:")),
        .image(ImageContent(source: .init(
            data: imageBase64String,
            media_type: .jpeg
        )))
    ])
)

let request = Anthropic.MessageRequest(
    model: .claude55Sonnet,
    messages: [message]
)
```

## Advanced Features

### System Messages

Set context and behavior with system messages:

```swift
let request = Anthropic.MessageRequest(
    model: .claude55Sonnet,
    messages: [
        Message(role: .user, content: "Explain quantum entanglement.")
    ],
    system: """
    You are a physics professor explaining complex concepts to undergraduate students.
    Use analogies and clear explanations.
    Avoid excessive technical jargon.
    """
)
```

### Request Options

Available options for message requests:

```swift
let request = Anthropic.MessageRequest(
    model: .claude55Sonnet,
    messages: messages,
    max_tokens: 1000,          // Maximum response length
    stop_sequences: ["END"],   // Custom stop sequences
    temperature: 0.7,          // Randomness (0.0 to 1.0)
    top_k: 10,                // Top-k sampling
    top_p: 0.9,               // Nucleus sampling
    metadata: Metadata(        // Request metadata
        user_id: "user123"
    )
)
```

### Thinking Blocks and Stop Reasons

Extended thinking is always on for `claude-opus-5-6`, `claude-sonnet-5-6`, `claude-fable-5-2` and `claude-mythos-5-2`, so their responses carry `thinking` (and sometimes `redacted_thinking`) content blocks ahead of the text.

- Thinking blocks decode as `.thinking` / `.redactedThinking` and are never returned by the text accessors (`content.string`, `content.text`, `delta.text`).
- When a tool is called, the assistant turn is sent back with its thinking blocks and signatures unmodified, as Anthropic requires.
- A block type the SDK does not model decodes as `.unknown(JSON)` and re-encodes unchanged.
- These models reject a non-default `temperature`, `top_p` or `top_k`, a `tool_choice` of `.any` or `.tool`, and a conversation that ends with an assistant message. Leave those unset.
- Thinking counts toward `max_tokens` (default 4096); raise it if replies are cut off with a `max_tokens` stop reason.

```swift
let response = try await anthropic.perform(request: request)
if response.isRefusal {
    // stop_reason == .refusal: the model declined; content may be empty or partial.
}
// Other stop reasons: .end_turn, .max_tokens, .stop_sequence, .tool_use, .pause_turn,
// and .unknown(String) for one this SDK does not know yet.
```

## Error Handling

Anthropic errors are typed for better handling:

```swift
do {
    let response = try await anthropic.perform(request: request)
} catch let error as AnthropicErrorResponse {
    switch error.error.type {
    case .invalidRequestError:
        print("Invalid request:", error.error.message)
    case .authenticationError:
        print("Authentication failed:", error.error.message)
    case .permissionError:
        print("Permission denied:", error.error.message)
    case .apiError:
        print("API error:", error.error.message)
    default:
        print("Error:", error.error.message)
    }
}
```

## Best Practices

1. **Model Selection**: 
   - Use Claude 5.5 Opus for long-running agentic coding and knowledge work
   - Use Claude 5.5 Sonnet for advanced analytical work in finance, science, and STEM fields
   - Use Claude 5.5 Haiku for real-time applications, chatbots, and cost-sensitive deployments
   - Use Claude Fable 5.1 for demanding reasoning and long-horizon agentic work

2. **System Messages**:
   - Keep system messages focused and specific
   - Use them to set context and constraints
   - Avoid contradictory or overly complex instructions

3. **Error Handling**:
   - Always handle potential API errors
   - Implement proper retry logic for transient failures
   - Monitor rate limits and token usage

4. **Tool Integration**:
   - Define clear, focused tool capabilities
   - Provide detailed descriptions for tools
   - Handle tool errors gracefully

5. **Performance**:
   - Use streaming for long responses
   - Implement proper connection management
   - Monitor and optimize token usage

## Additional Resources

- [Anthropic Claude API Documentation](https://docs.anthropic.com/claude/reference/)
- [Claude System Prompting Guide](https://docs.anthropic.com/claude/docs/system-prompting)
- [Claude Best Practices](https://docs.anthropic.com/claude/docs/best-practices)
