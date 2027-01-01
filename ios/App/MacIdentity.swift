#if os(macOS)
import CryptoKit
import Foundation
import NetworkExtension
import PrivycsCore
import Security

/// The client certificate of an IPSec profile on the Mac.
///
/// Given as `identityData`, macOS imports the certificate into the System
/// keychain on every save, and each import asks for an administrator. All IPSec
/// connections share one slot, so that is every switch between two of them.
/// Apple's documented way on the Mac is `identityReference`: the certificate is
/// imported once into the user's keychain and the profile only points to it.
@MainActor enum MacIdentity {
    private static let defaults = UserDefaults.standard
    private static let refsKey = "ikev2_identity_refs"       // certificate -> persistent reference
    private static let workedKey = "ikev2_identity_worked"   // certificates that connected by reference
    private static let failedKey = "ikev2_identity_failed"   // certificate -> failures before the first success

    /// How the profile in the system was written. Reading it back does not tell:
    /// macOS may fill in a reference of its own for `identityData`.
    private(set) static var savedByReference: Bool {
        get { defaults.bool(forKey: "ikev2_identity_by_reference") }
        set { defaults.set(newValue, forKey: "ikev2_identity_by_reference") }
    }

    /// Sets the certificate on `proto`. Returns true if it is a reference.
    @discardableResult
    static func apply(_ proto: NEVPNProtocolIKEv2, p12: Data, password: String?) -> Bool {
        let key = id(p12)
        if !givenUp(key), let ref = reference(key, p12, password ?? "") {
            proto.identityData = nil
            proto.identityDataPassword = nil
            proto.identityReference = ref
            savedByReference = true
            return true
        }
        proto.identityReference = nil
        proto.identityData = p12
        proto.identityDataPassword = password
        savedByReference = false
        return false
    }

    /// Remembers how a connect by reference ended. Should the system be unable
    /// to use the reference, the old way is taken after two failures. Once it has
    /// worked, a failure has another reason, such as the server or the network.
    static func record(p12: Data, connected: Bool) {
        let key = id(p12)
        var worked = Set(defaults.stringArray(forKey: workedKey) ?? [])
        var failed = defaults.dictionary(forKey: failedKey) as? [String: Int] ?? [:]
        if connected {
            guard worked.insert(key).inserted else { return }
            failed[key] = nil
            defaults.set(Array(worked), forKey: workedKey)
        } else {
            guard !worked.contains(key) else { return }
            failed[key, default: 0] += 1
        }
        defaults.set(failed, forKey: failedKey)
    }

    private static func givenUp(_ key: String) -> Bool {
        (defaults.dictionary(forKey: failedKey)?[key] as? Int ?? 0) >= 2
    }

    private static func id(_ p12: Data) -> String {
        SHA256.hash(data: p12).map { String(format: "%02x", $0) }.joined()
    }

    private static func reference(_ key: String, _ p12: Data, _ password: String) -> Data? {
        var refs = defaults.dictionary(forKey: refsKey) as? [String: Data] ?? [:]
        // Importing again could reset an "Always Allow", so reuse what is there.
        if let ref = refs[key], exists(ref) { return ref }

        var items: CFArray?
        let status = SecPKCS12Import(p12 as CFData, [kSecImportExportPassphrase as String: password] as CFDictionary, &items)
        guard status == errSecSuccess,
              let first = (items as? [[String: Any]])?.first,
              let identity = first[kSecImportItemIdentity as String] else {
            PrivycsLog.log("IPSec/IKEv2: certificate import failed (OSStatus \(status))")
            return nil
        }
        // On the Mac the import already stored the identity; ask for its reference.
        var found: CFTypeRef?
        let lookup = SecItemCopyMatching([
            kSecValueRef as String: identity,
            kSecReturnPersistentRef as String: true,
        ] as CFDictionary, &found)
        guard lookup == errSecSuccess, let ref = found as? Data else {
            PrivycsLog.log("IPSec/IKEv2: no reference for the certificate (OSStatus \(lookup))")
            return nil
        }
        refs[key] = ref
        defaults.set(refs, forKey: refsKey)
        PrivycsLog.log("IPSec/IKEv2: certificate stored in the user's keychain")
        return ref
    }

    private static func exists(_ ref: Data) -> Bool {
        SecItemCopyMatching([
            kSecValuePersistentRef as String: ref,
            kSecReturnAttributes as String: true,
        ] as CFDictionary, nil) == errSecSuccess
    }
}
#endif
