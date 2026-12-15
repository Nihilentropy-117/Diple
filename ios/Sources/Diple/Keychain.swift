import DipleCore
import Foundation
import Security

/// Server tokens live in the keychain, readable after the first unlock so background playback
/// with a locked phone can still reach the servers.
enum Keychain {
    private static let service = "diple"

    private static func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func get(_ account: String) -> String {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Keep `value` for `account`; an empty value forgets it. The token already kept is changed
    /// in place, never deleted first, so a write that fails leaves the old one working. False
    /// when the keychain refused; the reason goes to the log, without the token.
    @discardableResult
    static func set(_ value: String, for account: String) -> Bool {
        let status: OSStatus
        if value.isEmpty {
            let removed = SecItemDelete(query(account) as CFDictionary)
            status = removed == errSecItemNotFound ? errSecSuccess : removed
        } else {
            let fresh: [String: Any] = [
                kSecValueData as String: Data(value.utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            ]
            let updated = SecItemUpdate(query(account) as CFDictionary, fresh as CFDictionary)
            if updated == errSecItemNotFound {
                status = SecItemAdd(query(account).merging(fresh) { _, new in new } as CFDictionary, nil)
            } else {
                status = updated
            }
        }
        if status != errSecSuccess {
            let reason = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
            AppLog.note("keychain", "\(account) could not be \(value.isEmpty ? "removed" : "saved"): \(reason)")
        }
        return status == errSecSuccess
    }
}
