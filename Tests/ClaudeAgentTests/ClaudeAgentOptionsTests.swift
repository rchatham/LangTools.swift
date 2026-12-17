//
//  ClaudeAgentOptionsTests.swift
//  ClaudeAgentTests
//

import XCTest
import JSON
@testable import ClaudeAgent

final class ClaudeAgentOptionsTests: XCTestCase {
    func testDefaultsToABareHeadlessStreamingRun() {
        XCTAssertEqual(ClaudeAgentOptions().arguments, ["--bare", "-p", "--output-format", "stream-json", "--verbose"])
    }

    func testDropsBareWhenAsked() {
        XCTAssertEqual(ClaudeAgentOptions(bare: false).arguments.first, "-p")
    }

    func testMapsEveryOptionToItsFlag() {
        let options = ClaudeAgentOptions(
            model: "claude-sonnet-4-6",
            maxTurns: 4,
            maxBudgetUSD: 1.5,
            allowedTools: ["Read", "Bash(git status:*)"],
            disallowedTools: ["WebFetch"],
            permissionMode: .acceptEdits,
            permissionPromptTool: "mcp__host__approve",
            systemPrompt: "You are a release helper.",
            appendSystemPrompt: "Answer briefly.",
            resumeSessionID: "abc",
            mcpConfigPath: "/tmp/mcp.json",
            jsonSchema: .object(["type": .string("object"), "required": .array([.string("answer")])]),
            includePartialMessages: true,
            additionalArguments: ["--debug"]
        )
        XCTAssertEqual(options.arguments, [
            "--bare", "-p", "--output-format", "stream-json", "--verbose",
            "--include-partial-messages",
            "--model", "claude-sonnet-4-6",
            "--max-turns", "4",
            "--max-budget-usd", "1.5",
            "--allowedTools", "Read,Bash(git status:*)",
            "--disallowedTools", "WebFetch",
            "--permission-mode", "acceptEdits",
            "--permission-prompt-tool", "mcp__host__approve",
            "--system-prompt", "You are a release helper.",
            "--append-system-prompt", "Answer briefly.",
            "--resume", "abc",
            "--mcp-config", "/tmp/mcp.json",
            "--json-schema", #"{"required":["answer"],"type":"object"}"#,
            "--debug",
        ])
    }

    func testPermissionModeIsCodedAsItsString() throws {
        let data = try JSONEncoder().encode([ClaudeAgentPermissionMode.acceptEdits])
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"["acceptEdits"]"#)
        XCTAssertEqual(try JSONDecoder().decode([ClaudeAgentPermissionMode].self, from: data), [.acceptEdits])
    }
}

final class ClaudeAgentEnvironmentTests: XCTestCase {
    func testCopiesOnlyTheAllowlist() {
        let child = ClaudeAgentEnvironment.make(parent: [
            "PATH": "/usr/bin",
            "HOME": "/Users/me",
            "ANTHROPIC_API_KEY": "sk-test",
            "CLAUDE_CODE_OAUTH_TOKEN": "oauth-secret",
            "ANTHROPIC_AUTH_TOKEN": "bearer-secret",
            "OPENAI_API_KEY": "other-secret",
            "LANG": "",
        ])
        XCTAssertEqual(child, ["PATH": "/usr/bin", "HOME": "/Users/me", "ANTHROPIC_API_KEY": "sk-test"])
    }

    func testAnExplicitKeyWins() {
        let child = ClaudeAgentEnvironment.make(parent: ["ANTHROPIC_API_KEY": "from-parent"], apiKey: "from-app")
        XCTAssertEqual(child["ANTHROPIC_API_KEY"], "from-app")
    }

    func testCopiesCloudProviderSettings() {
        let parent = [
            "CLAUDE_CODE_USE_FOUNDRY": "1",
            "ANTHROPIC_FOUNDRY_RESOURCE": "my-resource",
            "ANTHROPIC_FOUNDRY_API_KEY": "foundry-key",
            "AWS_ACCESS_KEY_ID": "aws-id",
            "GOOGLE_APPLICATION_CREDENTIALS": "/tmp/sa.json",
        ]
        let child = ClaudeAgentEnvironment.make(parent: parent)
        XCTAssertEqual(child, parent)
        XCTAssertTrue(ClaudeAgentEnvironment.usesCloudProvider(child))
        XCTAssertFalse(ClaudeAgentEnvironment.usesCloudProvider(["ANTHROPIC_API_KEY": "sk-test", "CLAUDE_CODE_USE_VERTEX": ""]))
    }
}
