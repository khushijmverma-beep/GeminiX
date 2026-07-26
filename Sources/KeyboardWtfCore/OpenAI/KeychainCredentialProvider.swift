import Foundation
import Security

public final class KeychainCredentialProvider: ProviderCredentialProvider {
    private let service = "com.yourname.keyboardwtf"
    private let account = "openai-api-key"
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var cachedAPIKey: String?

    // The ad-hoc development build has no stable Apple signing identity, so
    // macOS can re-ask for the Keychain item whenever the executable changes.
    // Keep a local, user-owned cache after the one-time Keychain migration so
    // normal launches and API calls do not repeatedly trigger that prompt.
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func account(for provider: AIProvider) -> String { provider == .gemini ? "gemini-api-key" : account }
    private func cacheKey(for provider: AIProvider) -> String { "keyboard.wtf.credentials.\(service).\(account(for: provider))" }
    private func migrationAttemptedKey(for provider: AIProvider) -> String { "keyboard.wtf.credentials.migration-attempted.\(service).\(account(for: provider))" }

    public func apiKey() throws -> String? {
        try apiKey(for: .openAI)
    }

    public func apiKey(for provider: AIProvider) throws -> String? {
        let environmentName = provider == .gemini ? "GEMINI_API_KEY" : "OPENAI_API_KEY"
        if let environment = ProcessInfo.processInfo.environment[environmentName], !environment.isEmpty { return environment }
        lock.lock(); defer { lock.unlock() }
        let cacheKey = cacheKey(for: provider)
        if provider == .openAI, let cachedAPIKey, !cachedAPIKey.isEmpty { return cachedAPIKey }
        if let cached = defaults.string(forKey: cacheKey), !cached.isEmpty {
            if provider == .openAI { cachedAPIKey = cached }
            return cached
        }
        // Only attempt the legacy Keychain migration once. If the user denied
        // the prompt, subsequent requests fail cleanly instead of prompting on
        // every Realtime/Responses call. Saving a new key resets this marker.
        let migrationKey = migrationAttemptedKey(for: provider)
        guard !defaults.bool(forKey: migrationKey) else { return nil }
        defaults.set(true, forKey: migrationKey)
        let keychainAccount = account(for: provider)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: keychainAccount, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data, let value = String(data: data, encoding: .utf8) else { throw AppError.authentication }
        if provider == .openAI { cachedAPIKey = value }
        defaults.set(value, forKey: cacheKey)
        return value
    }

    public func save(apiKey: String) throws {
        try save(apiKey: apiKey, for: .openAI)
    }

    public func save(apiKey: String, for provider: AIProvider) throws {
        let clean = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw AppError.authentication }
        lock.lock(); defer { lock.unlock() }
        let keychainAccount = account(for: provider)
        let cacheKey = cacheKey(for: provider)
        let migrationKey = migrationAttemptedKey(for: provider)
        let attributes: [String: Any] = [kSecValueData as String: Data(clean.utf8), kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: keychainAccount]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query; attributes.forEach { insert[$0.key] = $0.value }
            // The local cache is deliberately written even when a rebuilt
            // ad-hoc executable cannot update the old Keychain ACL. This lets
            // the user continue without another password dialog; the next
            // stable-signed build can still migrate the item normally.
            _ = SecItemAdd(insert as CFDictionary, nil)
        }
        if provider == .openAI { cachedAPIKey = clean }
        defaults.set(clean, forKey: cacheKey)
        defaults.set(true, forKey: migrationKey)
    }

    public func delete() throws {
        try delete(for: .openAI)
    }

    public func delete(for provider: AIProvider) throws {
        lock.lock(); defer { lock.unlock() }
        let keychainAccount = account(for: provider)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: keychainAccount]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AppError.authentication }
        if provider == .openAI { cachedAPIKey = nil }
        defaults.removeObject(forKey: cacheKey(for: provider))
        defaults.removeObject(forKey: migrationAttemptedKey(for: provider))
    }
}
