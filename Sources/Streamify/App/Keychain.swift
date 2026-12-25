import Foundation
import Security

/// Stores keys where backups and other apps can't read them.
enum Keychain {
    private static let service = "com.pengubow.streamify"

    private static func query(_ name: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: name]
    }

    static func read(_ name: String) -> String? {
        var query = query(name)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Nil or an empty text removes the entry. Returns whether it worked.
    @discardableResult
    static func write(_ value: String?, to name: String) -> Bool {
        guard let value, !value.isEmpty else {
            let status = SecItemDelete(query(name) as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        // Downloads continue while the phone is locked, so the key has to stay readable then.
        let content: [CFString: Any] = [
            kSecValueData: Data(value.utf8), kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(query(name) as CFDictionary, content as CFDictionary)
        if status == errSecSuccess { return true }
        return SecItemAdd(query(name).merging(content) { $1 } as CFDictionary, nil) == errSecSuccess
    }
}
