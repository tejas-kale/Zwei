import Foundation
import Security
import Synchronization
import ZweiDomain

/// Where the paid AI Studio key every Gemini call uses is kept. In the app: the Keychain, synced through iCloud
/// Keychain. Never in Source, UserDefaults or logs.
public protocol GeminiKeyStore: Sendable {
    func load() async throws -> String?
    /// Saves the key; an empty one deletes it.
    func save(_ key: String) async throws
    func delete() async throws
}

/// For tests and previews.
public final class InMemoryGeminiKeyStore: GeminiKeyStore, Sendable {
    private let key: Mutex<String?>

    public init(initial: String? = nil) { key = Mutex(initial) }

    public func load() async throws -> String? { key.withLock { $0 } }

    public func save(_ key: String) async throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        self.key.withLock { $0 = trimmed.isEmpty ? nil : trimmed }
    }

    public func delete() async throws { key.withLock { $0 = nil } }
}

public struct GeminiKeyStoreError: Error, Hashable, Sendable, LocalizedError {
    public let status: OSStatus
    public var errorDescription: String? { "Gemini key Keychain error (\(status))." }
}

/// The Gemini key in the data-protection Keychain, synced through iCloud Keychain.
public struct KeychainGeminiKeyStore: GeminiKeyStore {
    public static let defaultService = "com.tejaskale.zwei.gemini"
    public static let defaultAccount = "ai-studio-api-key"

    public let service: String
    public let account: String

    public init(service: String = Self.defaultService, account: String = Self.defaultAccount) {
        self.service = service
        self.account = account
    }

    public func load() async throws -> String? {
        var query = baseQuery()
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw GeminiKeyStoreError(status: status) }
        let key = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    public func save(_ key: String) async throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return try await delete() }
        let data = Data(trimmed.utf8)
        let query = baseQuery()
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { throw GeminiKeyStoreError(status: updateStatus) }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw GeminiKeyStoreError(status: addStatus) }
    }

    public func delete() async throws {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw GeminiKeyStoreError(status: status) }
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanTrue!,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue!,
        ]
    }
}
