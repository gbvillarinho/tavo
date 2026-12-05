import Foundation
import Security

public struct SecretStoreError: Error, Equatable, LocalizedError {
    public var status: OSStatus
    public var message: String
    public var errorDescription: String? { message }

    public init(status: OSStatus, message: String) {
        self.status = status
        self.message = message
    }
}

/// Where secret values live. `keychain(service:)` is the real store; tests substitute an in-memory one
/// to exercise failures the Keychain can't be made to produce on demand.
public struct SecretStore: Sendable {
    public var read: @Sendable (_ account: String) throws(SecretStoreError) -> String?
    /// Creates or replaces the value.
    public var write: @Sendable (_ account: String, _ value: String, _ label: String) throws(SecretStoreError) -> Void
    /// Removing a value that doesn't exist succeeds.
    public var delete: @Sendable (_ account: String) throws(SecretStoreError) -> Void
    /// Whether a value exists, without reading it (no Keychain access prompt).
    public var contains: @Sendable (_ account: String) throws(SecretStoreError) -> Bool

    public init(
        read: @escaping @Sendable (String) throws(SecretStoreError) -> String?,
        write: @escaping @Sendable (String, String, String) throws(SecretStoreError) -> Void,
        delete: @escaping @Sendable (String) throws(SecretStoreError) -> Void,
        contains: @escaping @Sendable (String) throws(SecretStoreError) -> Bool
    ) {
        self.read = read
        self.write = write
        self.delete = delete
        self.contains = contains
    }

    /// Keychain account of a secret binding in a collection, keyed by this Mac's identity for it.
    public static func account(collection: UUID, binding: UUID) -> String {
        "\(collection.uuidString)/\(binding.uuidString)"
    }

    public static func account(globalBinding binding: UUID) -> String {
        "global/\(binding.uuidString)"
    }

    /// Looks a value up for resolution; failures become `.unavailable` with a readable reason.
    public func lookup(_ account: String) -> SecretLookup {
        do {
            return try read(account).map(SecretLookup.value) ?? .missing
        } catch {
            return .unavailable(error.message)
        }
    }

    /// Generic passwords in the login keychain. The data-protection keychain would need an entitlement
    /// backed by a team provisioning profile (it fails with -34018 without one), see ADR 0004.
    public static func keychain(service: String = "Tavo") -> SecretStore {
        @Sendable func query(_ account: String) -> [String: Any] {
            [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        }
        return SecretStore(
            read: { account throws(SecretStoreError) in
                var query = query(account)
                query[kSecReturnData as String] = true
                query[kSecMatchLimit as String] = kSecMatchLimitOne
                var result: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &result)
                if status == errSecItemNotFound { return nil }
                guard status == errSecSuccess, let data = result as? Data else { throw error(status) }
                return String(decoding: data, as: UTF8.self)
            },
            write: { account, value, label throws(SecretStoreError) in
                let data = Data(value.utf8)
                let update = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data, kSecAttrLabel as String: label] as CFDictionary)
                if update == errSecSuccess { return }
                guard update == errSecItemNotFound else { throw error(update) }
                var add = query(account)
                add[kSecValueData as String] = data
                add[kSecAttrLabel as String] = label
                let status = SecItemAdd(add as CFDictionary, nil)
                guard status == errSecSuccess else { throw error(status) }
            },
            delete: { account throws(SecretStoreError) in
                let status = SecItemDelete(query(account) as CFDictionary)
                guard status == errSecSuccess || status == errSecItemNotFound else { throw error(status) }
            },
            contains: { account throws(SecretStoreError) in
                var query = query(account)
                query[kSecReturnAttributes as String] = true
                query[kSecMatchLimit as String] = kSecMatchLimitOne
                var result: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &result)
                if status == errSecItemNotFound { return false }
                guard status == errSecSuccess else { throw error(status) }
                return true
            }
        )
    }

    private static func error(_ status: OSStatus) -> SecretStoreError {
        let reason = switch status {
        case errSecInteractionNotAllowed: "The Keychain is locked or can't ask for permission right now."
        case errSecAuthFailed, errSecUserCanceled: "Access to the Keychain item was denied."
        default: (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)."
        }
        return SecretStoreError(status: status, message: reason)
    }
}
