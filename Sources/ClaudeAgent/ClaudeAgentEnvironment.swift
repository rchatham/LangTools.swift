//
//  ClaudeAgentEnvironment.swift
//  ClaudeAgent
//
//  The environment the CLI process starts with. Only an allowlist of the parent's
//  variables is copied, so unrelated secrets in the host app never reach the child.
//

import Foundation

public enum ClaudeAgentEnvironment {
    /// Non-secret variables the CLI needs to find its tools and format output.
    public static let inheritedKeys: Set<String> = [
        "HOME",
        "LANG",
        "LC_ALL",
        "LC_CTYPE",
        "LOGNAME",
        "PATH",
        "SHELL",
        "TERM",
        "TMPDIR",
        "TZ",
        "USER",
    ]

    /// Flags that send the CLI's requests to a cloud provider instead of the Anthropic API.
    public static let cloudProviderFlags: Set<String> = [
        "CLAUDE_CODE_USE_BEDROCK",
        "CLAUDE_CODE_USE_VERTEX",
        "CLAUDE_CODE_USE_FOUNDRY",
    ]

    /// Variables that configure where the CLI sends API requests and how it signs in to a
    /// cloud provider. Copied only when set.
    public static let providerKeys: Set<String> = cloudProviderFlags.union([
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_BASE_URL",
        // Amazon Bedrock
        "AWS_REGION",
        "AWS_PROFILE",
        "AWS_ACCESS_KEY_ID",
        "AWS_SECRET_ACCESS_KEY",
        "AWS_SESSION_TOKEN",
        "AWS_BEARER_TOKEN_BEDROCK",
        // Google Cloud Vertex AI
        "ANTHROPIC_VERTEX_PROJECT_ID",
        "CLOUD_ML_REGION",
        "GOOGLE_APPLICATION_CREDENTIALS",
        // Microsoft Foundry
        "ANTHROPIC_FOUNDRY_RESOURCE",
        "ANTHROPIC_FOUNDRY_BASE_URL",
        "ANTHROPIC_FOUNDRY_API_KEY",
    ])

    /// Whether `environment` sends requests to Bedrock, Vertex AI or Foundry, which use their
    /// own credentials rather than `ANTHROPIC_API_KEY`.
    public static func usesCloudProvider(_ environment: [String: String]) -> Bool {
        cloudProviderFlags.contains { !(environment[$0] ?? "").isEmpty }
    }

    /// Builds the child's environment from `parent`.
    ///
    /// Subscription credentials such as `CLAUDE_CODE_OAUTH_TOKEN` are never copied:
    /// apps built on this module authenticate with an API key or a cloud provider.
    /// - Parameter apiKey: Used in place of the parent's `ANTHROPIC_API_KEY` when given.
    public static func make(parent: [String: String], apiKey: String? = nil) -> [String: String] {
        let keep = inheritedKeys.union(providerKeys)
        var child = parent.filter { key, value in keep.contains(key) && !value.isEmpty }
        if let apiKey, !apiKey.isEmpty { child["ANTHROPIC_API_KEY"] = apiKey }
        return child
    }
}
