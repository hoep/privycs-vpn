import Foundation
import Security

/// Keychain-backed Secret-Storage. Persistiert Strings (API-keys,
/// VPN-config-Content, ed25519-License-Keys) im iOS-Keychain mit
/// strenger Access-Class. Shared via App Group damit der
/// PacketTunnelProvider-Extension dieselben Secrets lesen kann.
///
/// **Privacy-Annahmen**:
/// - `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`: Secrets sind
///   nur lesbar während Device unlocked ist, NICHT vom Backup
///   wiederherstellbar (TIDeviceOnly).
/// - `kSecAttrAccessGroup`: alle Privycs-targets im App Group
///   teilen sich Keychain-Items (App + Tunnel-Extension + ggf.
///   Widget).
/// - `kSecAttrService`: stable identifier "com.privycs.vpn.secrets"
///   plus per-secret `kSecAttrAccount` als Lookup-Key.
///
/// Mirror der Android `SecretCrypto` Semantik, aber statt
/// AES-GCM-im-DataStore wird hier direkt Apple-Keychain genutzt
/// (Hardware-backed wenn StrongBox-equivalente Secure-Enclave da).
public actor KeychainSecretStore {

    public static let defaultAppGroup = "group.com.privycs.vpn"
    public static let service = "com.privycs.vpn.secrets"

    private let appGroup: String

    public init(appGroup: String = KeychainSecretStore.defaultAppGroup) {
        self.appGroup = appGroup
    }

    // MARK: — Public API

    /// Schreibt einen Secret-String unter `key` ins Keychain.
    /// Existierender Eintrag wird ersetzt. Wirft KeychainError bei
    /// jedem nicht-success OSStatus.
    public func set(_ value: String, for key: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw KeychainError.encodingFailed
        }
        try setData(data, for: key)
    }

    /// Liest einen Secret-String. Nil wenn kein Eintrag existiert.
    /// Wirft bei Keychain-Lesefehlern (außer NotFound).
    public func get(_ key: String) throws -> String? {
        guard let data = try getData(key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Replaces a value only if it is still `expected`. The old value stays in
    /// place when this returns false or throws.
    public func replace(_ expected: String, with value: String, for key: String) throws -> Bool {
        guard try get(key) == expected else { return false }
        try set(value, for: key)
        return true
    }

    /// The stored value, or `value` after storing it if there was none. One step
    /// on this actor, so two callers always get the same result. Throws, and
    /// stores nothing, when the Keychain cannot be read (locked device).
    public func getOrAdd(_ key: String, default value: String) throws -> String {
        if let existing = try get(key), !existing.isEmpty { return existing }
        try set(value, for: key)
        return value
    }

    /// Löscht einen Eintrag. Kein Error wenn nicht existiert.
    public func delete(_ key: String) throws {
        #if os(macOS)
        try secrets.delete(key)
        #else
        try Self.remove(baseQuery(for: key))
        #endif
    }

    /// Listet alle Keys die unter dem service+access-group im
    /// Keychain liegen. Nützlich für Migration + Diagnostics.
    public func listKeys() throws -> [String] {
        var query = scope
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        // SecItemCopyMatching needs the attribute query without value
        _ = query.removeValue(forKey: kSecReturnData as String)

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return []
        }
        if status != errSecSuccess {
            throw KeychainError.osStatus(status)
        }
        guard let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
    }

    /// Löscht ALLE Privycs-Keychain-Einträge. Verwendet bei
    /// "Reset App" oder vollständigem Uninstall-Cleanup. Nicht
    /// verwechseln mit per-key delete.
    public func wipeAll() throws {
        try Self.remove(scope)
    }

    // MARK: — Binary-Data API (für JSON/Codable serialisierte
    //          Container — Pools, SavedConnections etc.)

    public func setData(_ data: Data, for key: String) throws {
        #if os(macOS)
        try secrets.write(key, data)
        #else
        try Self.store(data, baseQuery(for: key))
        #endif
    }

    public func getData(_ key: String) throws -> Data? {
        #if os(macOS)
        return try secrets.read(key)
        #else
        return try Self.load(baseQuery(for: key))
        #endif
    }

    // MARK: — Private helpers

    private static func store(_ data: Data, _ query: [String: Any]) throws {
        // Update wenn existiert, sonst Add. Atomic via SecItem APIs.
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        if status != errSecItemNotFound { throw KeychainError.osStatus(status) }
        try add(data, query)
    }

    private static func add(_ data: Data, _ query: [String: Any]) throws {
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(attrs as CFDictionary, nil)
        if status != errSecSuccess { throw KeychainError.osStatus(status) }
    }

    private static func load(_ base: [String: Any]) throws -> Data? {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        if status != errSecSuccess { throw KeychainError.osStatus(status) }
        return result as? Data
    }

    private static func remove(_ query: [String: Any]) throws {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw KeychainError.osStatus(status)
        }
    }

    /// All our entries. On macOS without an access group: the system then uses
    /// the first one in `keychain-access-groups`, which the app and the tunnel
    /// extension share. An app group is no keychain group there.
    private var scope: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainSecretStore.service,
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #else
        query[kSecAttrAccessGroup as String] = appGroup
        #endif
        return query
    }

    private func baseQuery(for key: String) -> [String: Any] {
        var query = scope
        query[kSecAttrAccount as String] = key
        return query
    }

    #if os(macOS)
    private var secrets: MovingSecrets {
        let inExtension = Bundle.main.bundlePath.hasSuffix(".appex")
        return MovingSecrets(
            new: Self.vault { self.baseQuery(for: $0) },
            old: inExtension ? nil : Self.vault { Self.loginKeychainQuery(for: $0) },
            isUnavailable: { ($0 as? KeychainError) == .osStatus(errSecMissingEntitlement) })
    }

    private static func vault(_ query: @escaping (String) -> [String: Any]) -> SecretVault {
        SecretVault(read: { try load(query($0)) }, write: { try store($1, query($0)) },
                    add: { try add($1, query($0)) }, delete: { try remove(query($0)) })
    }

    /// Where versions before 1.1.6.6 kept the entries.
    private static func loginKeychainQuery(for key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainSecretStore.service,
            kSecAttrAccount as String: key,
            kSecUseDataProtectionKeychain as String: false,
        ]
    }
    #endif
}

/// Keychain-spezifische Errors. `osStatus` wraps die rohen OSStatus
/// codes für Debug-Lookups (siehe Apple `SecBase.h` für Bedeutungen).
public enum KeychainError: Error, Equatable {
    case osStatus(OSStatus)
    case encodingFailed

    public var localizedDescription: String {
        switch self {
        case .osStatus(let code):
            if let message = SecCopyErrorMessageString(code, nil) as String? {
                return "Keychain error (\(code)): \(message)"
            }
            return "Keychain error (\(code))"
        case .encodingFailed:
            return "Failed to encode value as UTF-8 data"
        }
    }
}

// MARK: — Canonical key namespace

/// Sammlung der stabilen Lookup-Keys für unsere Secrets. Eine
/// Stelle damit nichts driftet zwischen ConnectionRepository,
/// PacketTunnelProvider, Migration-Tooling.
public enum KeychainKey {
    /// Privycs Gateway API-Key. Plaintext API-key string.
    public static let apiKey = "gateway.api_key"

    /// Per-protocol-config encrypted content. Key-form
    /// "config.<connection-id>.<config-id>".
    public static func protocolConfig(connectionID: String, configID: String) -> String {
        "config.\(connectionID).\(configID)"
    }

    /// Per-pool-member encrypted config-content. Key-form
    /// "pool.<pool-id>.<member-id>".
    public static func poolMemberConfig(poolID: String, memberID: String) -> String {
        "pool.\(poolID).\(memberID)"
    }

    /// Pro-tier license-key as raw ed25519-signed base64 token.
    /// Anchor file für Cross-Platform License-Redeem.
    public static let proLicense = "license.pro"

    /// Persistente install-UUID für anonymous crash-reporting.
    /// Lebt im Keychain damit ein App-Reset auch die UUID killt
    /// (im Gegensatz zu UserDefaults das in iCloud-Backup landet).
    public static let installUUID = "telemetry.install_uuid"
}
