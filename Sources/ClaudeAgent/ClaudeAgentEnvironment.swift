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

    /// Variables that configure where the CLI sends API requests. Copied only when set.
    public static let providerKeys: Set<String> = [
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_BASE_URL",
        "CLAUDE_CODE_USE_BEDROCK",
        "CLAUDE_CODE_USE_VERTEX",
        "AWS_REGION",
        "AWS_PROFILE",
        "ANTHROPIC_VERTEX_PROJECT_ID",
        "CLOUD_ML_REGION",
    ]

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
