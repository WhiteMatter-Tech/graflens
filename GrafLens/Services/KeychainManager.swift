import Foundation
import Security

enum KeychainManager {
    // Both targets declare the same first Keychain access group. New items
    // use that group by default, with the signing team's prefix added by Xcode.
    private static let service = "tech.whitematter.graflens.credentials"

    static func save(key: String, data: Data) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: service,
        ]
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            let added = SecItemAdd(query.merging(values) { _, value in value } as CFDictionary, nil)
            if added == errSecDuplicateItem {
                return SecItemUpdate(query as CFDictionary, values as CFDictionary) == errSecSuccess
            }
            return added == errSecSuccess
        }
        return status == errSecSuccess
    }

    enum ReadError: Error { case unavailable }

    private static func read(key: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw ReadError.unavailable }
        return data
    }

    static func delete(key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: service,
        ]
        SecItemDelete(query as CFDictionary)
    }

    // Convenience for strings
    static func saveString(_ value: String, forKey key: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        return save(key: key, data: data)
    }

    // Connection-specific key storage
    static func saveAPIKey(_ apiKey: String, forConnectionID id: UUID) -> Bool {
        saveString(apiKey, forKey: "graflens.apikey.\(id.uuidString)")
    }

    static func readAPIKey(forConnectionID id: UUID) throws -> String? {
        guard let data = try read(key: "graflens.apikey.\(id.uuidString)") else { return nil }
        guard let token = String(data: data, encoding: .utf8), !token.isEmpty else { throw ReadError.unavailable }
        return token
    }

    static func deleteAPIKey(forConnectionID id: UUID) {
        delete(key: "graflens.apikey.\(id.uuidString)")
    }
}
