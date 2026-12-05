import Foundation
import Security

/// Keychain home for RFC 8784 PPK secrets, and the source of the
/// *persistent reference* that `NEVPNIKEv2PPKConfiguration` demands.
///
/// Apple's PPK API takes no secret. The initializer is
///
/// ```objc
/// - (instancetype)initWithIdentifier:(NSString *)identifier
///                   keychainReference:(NSData *)keychainReference;
/// ```
///
/// and `keychainReference` is documented as "a persistent reference to
/// a keychain item of class kSecClassGenericPassword containing the
/// PPK". `identifier` and `keychainReference` are both `readonly`, so
/// there is no way to hand the bytes over inline the way
/// `identityData` takes a PKCS#12. The secret has to exist as a
/// keychain item first; this type puts it there and hands back the
/// reference.
///
/// Accessibility is `AfterFirstUnlockThisDeviceOnly`, deliberately one
/// notch weaker than `KeychainSecretStore`'s `WhenUnlocked...`: an
/// on-demand VPN rule can fire while the device is locked, and a PPK
/// the IKEv2 daemon cannot read at that moment means the reconnect
/// fails. `ThisDeviceOnly` still keeps the key out of backups and off
/// other devices.
///
/// **Unverified until a device says otherwise:** the tunnel is run by
/// Apple's own IKEv2 daemon, not by our extension, so whether that
/// process can resolve a persistent reference to an item created under
/// our access group is not documented anywhere and there is no
/// published PPK sample code. The access group below matches the one
/// the rest of the app already uses successfully; it is the first knob
/// to turn if a device reports a keychain error instead of a PPK
/// mismatch.
public struct PPKKeychainStore: Sendable {

    /// Separate service from `KeychainSecretStore.service`: these items
    /// are read by the system IKEv2 daemon rather than by us, and a
    /// `wipeAll()` of app secrets should not silently strip the PPKs
    /// out from under live VPN configurations.
    public static let service = "com.privycs.vpn.ppk"

    private let accessGroup: String

    public init(accessGroup: String = KeychainSecretStore.defaultAppGroup) {
        self.accessGroup = accessGroup
    }

    /// Store `material` (idempotently) and return the persistent
    /// reference for `NEVPNIKEv2PPKConfiguration`.
    ///
    /// When an item for this identifier already holds exactly these
    /// bytes, its existing reference is returned and nothing is
    /// written — a rotated PPK keeps the same identifier only if the
    /// gateway reuses it, and re-adding an unchanged item would
    /// invalidate references held by an already-saved VPN
    /// configuration.
    public func persistentReference(for material: PPKMaterial) throws -> Data {
        if let existing = try lookup(identifier: material.identifier) {
            if existing.secret == material.secret {
                return existing.reference
            }
            // Same identifier, different key: the gateway rotated it.
            // Replace the item, which yields a fresh reference — the
            // caller must re-save the VPN configuration for it.
            try delete(identifier: material.identifier)
        }
        return try add(material)
    }

    /// Remove the item for one identifier. Not part of the connect
    /// path; used by cleanup when a connection is deleted.
    public func delete(identifier: String) throws {
        let status = SecItemDelete(baseQuery(identifier: identifier) as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw KeychainError.osStatus(status)
        }
    }

    // MARK: — Private

    private struct Existing {
        let secret: Data
        let reference: Data
    }

    private func lookup(identifier: String) throws -> Existing? {
        var query = baseQuery(identifier: identifier)
        query[kSecReturnData as String] = true
        query[kSecReturnPersistentRef as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        if status != errSecSuccess { throw KeychainError.osStatus(status) }

        // Asking for more than one return type yields a dictionary. The
        // read-back key is kSecValuePersistentRef — kSecReturnPersistentRef
        // is the request flag only, and there is no kSecPersistentRef.
        guard let dict = result as? [String: Any],
              let secret = dict[kSecValueData as String] as? Data,
              let reference = dict[kSecValuePersistentRef as String] as? Data else {
            return nil
        }
        return Existing(secret: secret, reference: reference)
    }

    private func add(_ material: PPKMaterial) throws -> Data {
        var attrs = baseQuery(identifier: material.identifier)
        attrs[kSecValueData as String] = material.secret
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        attrs[kSecReturnPersistentRef as String] = true

        var result: AnyObject?
        let status = SecItemAdd(attrs as CFDictionary, &result)
        if status != errSecSuccess { throw KeychainError.osStatus(status) }
        // A single return type yields the bare value, not a dictionary.
        guard let reference = result as? Data else {
            throw PPKKeychainError.noPersistentReference
        }
        return reference
    }

    private func baseQuery(identifier: String) -> [String: Any] {
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: PPKKeychainStore.service,
            kSecAttrAccount as String: identifier,
            kSecAttrAccessGroup as String: accessGroup,
        ]
    }
}

/// Failures specific to the PPK keychain item, beyond the raw
/// `OSStatus` cases `KeychainError` already carries.
public enum PPKKeychainError: LocalizedError, Equatable {
    /// `SecItemAdd` reported success but returned no persistent
    /// reference, so there is nothing to point the IKEv2
    /// configuration at.
    case noPersistentReference

    public var errorDescription: String? {
        switch self {
        case .noPersistentReference:
            return "The keychain stored the post-quantum key (PPK) but returned no reference for it"
        }
    }
}
