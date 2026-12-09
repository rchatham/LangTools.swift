import XCTest
import KeychainAccess
import ToolKit
@testable import Chat

final class AuthSessionStoreTests: XCTestCase {
    private var keychain: Keychain!
    private var store: AuthSessionStore!

    override func setUp() {
        super.setUp()
        keychain = Keychain(service: "AuthSessionStoreTests.\(UUID().uuidString)")
        store = AuthSessionStore(keychain: keychain)
    }

    override func tearDown() {
        try? keychain.removeAll()
        super.tearDown()
    }

    func testSaveAndLoadSession() throws {
        let session = AccountSession(
            provider: .openAI,
            accountIdentifier: "user@example.com",
            accessToken: "token",
            refreshToken: "refresh-token",
            idToken: "id-token",
            tokenType: "Bearer",
            accessibleModelIDs: ["gpt-4o-mini", "gpt-5.3-codex-spark"]
        )

        try store.save(session)
        let loaded = try store.session(for: .openAI)

        XCTAssertEqual(loaded?.id, session.id)
        XCTAssertEqual(loaded?.accountIdentifier, session.accountIdentifier)
        XCTAssertEqual(loaded?.accessibleModelIDs, session.accessibleModelIDs)
        // OpenAI sessions keep real tokens in the keychain: the CLI bridge and
        // backend exchange rely on them. Only helper-managed marker sessions
        // scrub credentials.
        XCTAssertEqual(loaded?.accessToken, session.accessToken)
        XCTAssertEqual(loaded?.refreshToken, session.refreshToken)
        XCTAssertEqual(loaded?.idToken, session.idToken)
        XCTAssertEqual(loaded?.tokenType, session.tokenType)
        XCTAssertNil(loaded?.expiresAt)
    }

    func testLoadOlderSessionPayloadWithoutNewOptionalFields() throws {
        let json = """
        {
          "id": "\(UUID())",
          "provider": "openAI",
          "accountIdentifier": "user@example.com",
          "accessToken": "token",
          "refreshToken": "refresh-token",
          "expiresAt": null,
          "accessibleModelIDs": ["gpt-5.3-codex-spark"],
          "createdAt": 0
        }
        """
        try keychain.set(json, key: "openAI:accountSession")

        let loaded = try store.session(for: .openAI)

        XCTAssertEqual(loaded?.accountIdentifier, "user@example.com")
        XCTAssertEqual(loaded?.accessToken, "token")
        XCTAssertEqual(loaded?.refreshToken, "refresh-token")
        XCTAssertNil(loaded?.idToken)
        XCTAssertNil(loaded?.tokenType)

        // OpenAI credentials are preserved for the CLI bridge and backend
        // exchange; the payload is only normalized, not scrubbed. Loading moves
        // the legacy one-item-per-secret entry into the service's vault, so read
        // it back through a fresh vault (bypassing the shared cache) and check
        // the legacy item is gone.
        let freshVault = SecretVault(backend: KeychainSecretVaultBackend(service: keychain.service))
        let rewritten = try XCTUnwrap(freshVault.value(forKey: "openAI:accountSession"))
        XCTAssertTrue(rewritten.contains("refresh-token"))
        XCTAssertTrue(rewritten.contains("token"))
        XCTAssertNil(try keychain.getString("openAI:accountSession"))
    }

    func testClaudeCodeCredentialsArePreserved() throws {
        let session = AccountSession(
            provider: .claudeCode,
            accountIdentifier: "claude-user",
            accessToken: "claude-access",
            refreshToken: "claude-refresh",
            idToken: "claude-id",
            tokenType: "Bearer"
        )

        try store.save(session)

        XCTAssertEqual(try store.session(for: .claudeCode), session)
    }

    func testRemoveSession() throws {
        let session = AccountSession(
            provider: .claudeCode,
            accountIdentifier: "claude-user",
            accessToken: "token"
        )

        try store.save(session)
        try store.removeSession(for: .claudeCode)

        XCTAssertNil(try store.session(for: .claudeCode))
    }
}
