import Foundation
import Security

extension CertProfile {
    /// `P12Reader` on top of the system.
    ///
    /// Before macOS 15 `SecPKCS12Import` always puts the key into the user's
    /// login keychain. A check that runs every hour must not do that, so IPSec
    /// certificates are neither watched nor renewed there; OpenVPN is not
    /// affected. On iOS the import never touches the keychain.
    public static func readP12(_ p12: Data, _ password: String) -> Data? {
        var options: [String: Any] = [kSecImportExportPassphrase as String: password]
        #if os(macOS)
        guard #available(macOS 15.0, *) else { return nil }
        options[kSecImportToMemoryOnly as String] = true
        #endif
        var raw: CFArray?
        guard SecPKCS12Import(p12 as CFData, options as CFDictionary, &raw) == errSecSuccess,
              let entries = raw as? [[String: Any]],
              let any = entries.compactMap({ $0[kSecImportItemIdentity as String] }).first,
              CFGetTypeID(any as CFTypeRef) == SecIdentityGetTypeID() else { return nil }
        let identity = any as! SecIdentity // type checked above
        var cert: SecCertificate?
        var key: SecKey?
        guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert,
              SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, let key,
              let fromKey = SecKeyCopyPublicKey(key), let fromCert = SecCertificateCopyKey(cert),
              let a = SecKeyCopyExternalRepresentation(fromKey, nil),
              let b = SecKeyCopyExternalRepresentation(fromCert, nil),
              (a as Data) == (b as Data) else { return nil }
        return SecCertificateCopyData(cert) as Data
    }
}
