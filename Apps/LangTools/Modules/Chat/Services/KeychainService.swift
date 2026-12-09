//
//  KeychainService.swift
//
//  Created by Reid Chatham on 1/20/23.
//

import Foundation
import KeychainAccess

public protocol KeychainSecretStoring {
    func setSecret(_ value: String, forKey key: String) throws
    func readSecret(forKey key: String) throws -> String?
    func removeSecret(forKey key: String) throws
}

public enum CodexHelperTokenStoreError: LocalizedError, Equatable {
    case verificationFailed

    public var errorDescription: String? {
        "The Codex helper token could not be verified after updating Keychain."
    }
}

public final class CodexHelperTokenStore {
    public static let key = "codexHelperToken"
    public static var shared: CodexHelperTokenStore {
        ChatUITestEnvironment.isFixtureActive ? fixtureInstance : ordinaryInstance
    }
    private static let ordinaryInstance = CodexHelperTokenStore(keychain: KeychainService(keychain: Keychain(service: "com.reidchatham.LangTools_Example")))
    private static let fixtureInstance = CodexHelperTokenStore(keychain: KeychainService(keychain: Keychain(service: ChatUITestEnvironment.fixtureKeychainService)))
    private let cache = CredentialReadCache<String>()

    public func invalidateCache() { cache.invalidate() }

    private let defaults: UserDefaults
    private let keychain: KeychainSecretStoring

    public init(defaults: UserDefaults = .standard, keychain: KeychainSecretStoring = KeychainService.shared) {
        self.defaults = defaults
        self.keychain = keychain
    }

    public func token() -> String {
        do {
            return try loadToken()
        } catch {
            // Fail closed: if secure storage is unavailable, do not return the
            // legacy plaintext token as a usable credential. Retain the legacy
            // value in UserDefaults so a future migration can retry, but expose
            // no usable token until Keychain persistence succeeds.
            NSLog("Unable to migrate the Codex helper token to Keychain: %@", error.localizedDescription)
            return ""
        }
    }

    public func loadToken() throws -> String {
        try cache.read(Self.key) { try loadPersistedToken() } ?? ""
    }

    private func loadPersistedToken() throws -> String {
        if let stored = try keychain.readSecret(forKey: Self.key) {
            return stored
        }
        guard let legacy = defaults.string(forKey: Self.key), legacy.isEmpty == false else {
            return ""
        }

        try replaceKeychainValue(with: legacy)
        defaults.removeObject(forKey: Self.key)
        return legacy
    }

    public func setToken(_ value: String) throws {
        try cache.write(Self.key, value: value) {
            try replaceKeychainValue(with: value.isEmpty ? nil : value)
            defaults.removeObject(forKey: Self.key)
        }
    }

    private func replaceKeychainValue(with value: String?) throws {
        let previous = try keychain.readSecret(forKey: Self.key)
        do {
            if let value {
                try keychain.setSecret(value, forKey: Self.key)
            } else {
                try keychain.removeSecret(forKey: Self.key)
            }
            guard try keychain.readSecret(forKey: Self.key) == value else {
                throw CodexHelperTokenStoreError.verificationFailed
            }
        } catch {
            if let previous {
                try keychain.setSecret(previous, forKey: Self.key)
            } else {
                try keychain.removeSecret(forKey: Self.key)
            }
            throw error
        }
    }
}

public class KeychainService: KeychainSecretStoring {
    /// Returns the shared instance. When a validated fixture environment is
    /// active the instance uses the fixture-isolated Keychain service;
    /// otherwise it uses the ordinary app service.
    public static var shared: KeychainService {
        if ChatUITestEnvironment.isFixtureActive {
            return fixtureInstance
        }
        return ordinaryInstance
    }

    /// The ordinary app Keychain service — never changed by fixture state.
    private static let ordinaryInstance = KeychainService(
        keychain: Keychain(service: "com.reidchatham.LangTools_Example")
    )

    /// The fixture-isolated Keychain service. Lazily created so the fixture
    /// namespace is never touched during normal app runs.
    private static let fixtureInstance = KeychainService(
        keychain: Keychain(service: ChatUITestEnvironment.fixtureKeychainService)
    )

    let keychain: Keychain
    private let apiKeyCache = CredentialReadCache<String>()

    /// Call only for an explicit retry or after credentials change outside this process.
    public func invalidateAPIKeyCache() { apiKeyCache.invalidate() }

    public init(keychain: Keychain = Keychain(service: "com.reidchatham.LangTools_Example")) {
        self.keychain = keychain
    }

    public func saveApiKey(apiKey: String, for service: APIService) {
        do { try apiKeyCache.write("\(service.rawValue):apiKey", value: apiKey) { try keychain.set(apiKey, key: "\(service.rawValue):apiKey") }}
        catch { print("Error saving API key to keychain: \(error)")}
    }

    public func getApiKey(for service: APIService) -> String? {
        do { return try apiKeyCache.read("\(service.rawValue):apiKey") { try keychain.getString("\(service.rawValue):apiKey") } }
        catch { print("Error fetching API key from keychain: \(error)"); return nil}
    }

    public func deleteApiKey(for service: APIService) {
        do { try apiKeyCache.write("\(service.rawValue):apiKey", value: nil) { try keychain.remove("\(service.rawValue):apiKey") }}
        catch { print("Error deleting API key from keychain: \(error)")}
    }

    public func setSecret(_ value: String, forKey key: String) throws {
        try keychain.set(value, key: key)
    }

    public func readSecret(forKey key: String) throws -> String? {
        try keychain.getString(key)
    }

    public func removeSecret(forKey key: String) throws {
        try keychain.remove(key)
    }

    @discardableResult
    public func saveSecret(_ value: String, forKey key: String) -> Bool {
        do {
            try keychain.set(value, key: key)
            return true
        } catch {
            print("Error saving secret to keychain: \(error)")
            return false
        }
    }

    public func secret(forKey key: String) -> String? {
        do { return try keychain.getString(key) }
        catch { print("Error fetching secret from keychain: \(error)"); return nil }
    }

    public func deleteSecret(forKey key: String) {
        do { try keychain.remove(key) }
        catch { print("Error deleting secret from keychain: \(error)") }
    }
}

/// Process-local only. Serializes concurrent reads and remembers missing values and
/// failures so redraws cannot repeatedly trigger a denied Keychain prompt.
/// I/O holds the lock to avoid duplicate prompts; a pending prompt also blocks
/// other reads (including cache hits) and writes on this cache instance.
final class CredentialReadCache<Value> {
    private let lock = NSLock()
    private var values: [String: Result<Value?, Error>] = [:]

    func read(_ key: String, load: () throws -> Value?) throws -> Value? {
        lock.lock()
        defer { lock.unlock() }
        if let cached = values[key] { return try cached.get() }
        let result = Result { try load() }
        values[key] = result
        return try result.get()
    }

    func write(_ key: String, value: Value?, persist: () throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        try persist()
        values[key] = .success(value)
    }

    func invalidate() {
        lock.lock()
        defer { lock.unlock() }
        values.removeAll()
    }
}
