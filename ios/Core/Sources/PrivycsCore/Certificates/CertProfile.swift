import Foundation

/// Reading and replacing the client certificate inside a stored profile.
///
/// Pure functions over the profile text: no network, no logging, and errors
/// never carry profile content. Same rules as desktop/cert_identity.go and
/// Android's CertProfile.kt. Foundation only, so it can be tested off a Mac;
/// opening a PKCS#12 is passed in (`P12Reader.swift`).
public enum CertProfile {

    public struct NotUsable: Error, Equatable {
        public let reason: String
    }

    /// What the renewal needs to know about a certificate.
    public struct ClientCert: Equatable, Sendable {
        public let der: Data
        public let notAfter: Date
        let issuer: Data
        let authorityKeyID: Data?
        /// Contents of the subjectPublicKey BIT STRING.
        let publicKey: Data
    }

    /// Opens a PKCS#12 and returns its client certificate (DER), but only when
    /// the bundle holds the private key that belongs to it.
    public typealias P12Reader = (_ p12: Data, _ password: String) -> Data?

    /// The client certificate, or nil when there is none that can be read.
    public static func clientCert(_ proto: VpnProtocol, _ content: String, p12: P12Reader = readP12) -> ClientCert? {
        try? checkedCert(proto, content, p12: p12)
    }

    /// End of the certificate if it is over, else nil.
    public static func expiredSince(_ proto: VpnProtocol, _ content: String, now: Date = Date(), p12: P12Reader = readP12) -> Date? {
        guard let end = clientCert(proto, content, p12: p12)?.notAfter, end < now else { return nil }
        return end
    }

    /// Puts certificate and key of `fetched` into `current` and leaves
    /// everything else as it is. Throws unless the new certificate is complete,
    /// ends later and has the same issuer. A profile only stores
    /// "gw-<protocol>-<id>", so after switching to another gateway the same id
    /// can belong to a different device; the issuer tells them apart.
    public static func renewed(_ proto: VpnProtocol, current: String, fetched: String, p12: P12Reader = readP12) throws -> String {
        let old = try checkedCert(proto, current, p12: p12)
        let new = try checkedCert(proto, fetched, p12: p12)
        guard old.issuer == new.issuer, old.authorityKeyID == new.authorityKeyID else {
            throw NotUsable(reason: "the certificate comes from another certificate authority")
        }
        guard new.notAfter > old.notAfter else {
            throw NotUsable(reason: "the gateway still has the current certificate")
        }
        let merged = proto == .openvpn
            ? try mergeOvpn(current, fetched)
            : try mergeSswan(current, fetched)
        guard clientCert(proto, merged, p12: p12) == new else {
            throw NotUsable(reason: "merged profile is not usable")
        }
        return merged
    }

    /// The number in "gw-<protocol>-<id>". It is NOT unique across protocols.
    public static func gatewayID(_ configID: String, _ proto: VpnProtocol) -> Int? {
        let prefix = "gw-\(proto.rawValue)-"
        guard configID.hasPrefix(prefix) else { return nil }
        let rest = String(configID.dropFirst(prefix.count))
        guard let n = Int(rest), n > 0, String(n) == rest else { return nil }
        return n
    }

    /// The certificate text to start a tunnel with: `stored` if it is the same
    /// profile with a later certificate, else `system`. The system's copy can
    /// lag behind while its tunnel stays up.
    public static func newest(_ proto: VpnProtocol, system: String, stored: String?, p12: P12Reader = readP12) -> String {
        guard let stored, stored != system,
              let merged = try? renewed(proto, current: system, fetched: stored, p12: p12) else { return system }
        return merged
    }

    // MARK: Expiry as an error text that the app can translate

    public static let expiredErrorPrefix = "certificate_expired:"

    private static var dayFormat: DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }

    public static func expiredError(_ date: Date) -> String { expiredErrorPrefix + dayFormat.string(from: date) }

    public static func expiryDate(fromError text: String) -> Date? { dayFormat.date(from: text) }

    private static func checkedCert(_ proto: VpnProtocol, _ content: String, p12: P12Reader) throws -> ClientCert {
        switch proto {
        case .openvpn: return try ovpnCert(content)
        case .ipsec: return try sswanCert(content, p12: p12)
        default: throw NotUsable(reason: "protocol has no certificate")
        }
    }

    // MARK: - OpenVPN

    private static func ovpnCert(_ content: String) throws -> ClientCert {
        let text = content as NSString
        guard let certRange = block(text, "cert"), let keyRange = block(text, "key") else {
            throw NotUsable(reason: "no inline certificate and key")
        }
        let (_, der) = try pem(text.substring(with: certRange)) { $0 == "CERTIFICATE" }
        let (type, key) = try pem(text.substring(with: keyRange)) { $0.hasSuffix("PRIVATE KEY") }
        let cert = try parse(der)
        guard publicKey(ofPrivateKey: [UInt8](key), type: type) == cert.publicKey else {
            throw NotUsable(reason: "certificate and key do not form a pair")
        }
        return cert
    }

    private static func mergeOvpn(_ current: String, _ fetched: String) throws -> String {
        let source = fetched as NSString
        var result = current as NSString
        for tag in ["cert", "key"] {
            guard let from = block(source, tag), let to = block(result, tag) else {
                throw NotUsable(reason: "no inline certificate and key")
            }
            result = result.replacingCharacters(in: to, with: source.substring(with: from)) as NSString
        }
        return result as String
    }

    /// Range between `<tag>` and `</tag>`, if there is exactly one such block.
    private static func block(_ text: NSString, _ tag: String) -> NSRange? {
        let re = try? NSRegularExpression(
            pattern: "^[ \\t]*<\(tag)>[ \\t]*\\r?\\n(.*?)^[ \\t]*</\(tag)>",
            options: [.anchorsMatchLines, .dotMatchesLineSeparators])
        let hits = re?.matches(in: text as String, range: NSRange(location: 0, length: text.length)) ?? []
        return hits.count == 1 ? hits[0].range(at: 1) : nil
    }

    private static func pem(_ text: String, _ wanted: (String) -> Bool) throws -> (String, Data) {
        let ns = text as NSString
        let re = try? NSRegularExpression(pattern: "-----BEGIN ([A-Z0-9 ]+)-----([^-]*)-----END \\1-----")
        for m in re?.matches(in: text, range: NSRange(location: 0, length: ns.length)) ?? [] {
            let type = ns.substring(with: m.range(at: 1))
            guard wanted(type) else { continue }
            let body = ns.substring(with: m.range(at: 2)).filter { !$0.isWhitespace }
            if let der = Data(base64Encoded: body), !der.isEmpty { return (type, der) }
            break
        }
        throw NotUsable(reason: "PEM block missing or damaged")
    }

    // MARK: - IPSec

    private static func object(_ content: String) throws -> [String: Any] {
        // Not the parser's error: it can quote the input.
        guard let top = (try? JSONSerialization.jsonObject(with: Data(content.utf8))) as? [String: Any] else {
            throw NotUsable(reason: "not valid .sswan JSON")
        }
        return top
    }

    private static func sswanCert(_ content: String, p12: P12Reader) throws -> ClientCert {
        let top = try object(content)
        guard let addr = (top["remote"] as? [String: Any])?["addr"] as? String, !addr.isEmpty else {
            throw NotUsable(reason: "no server address")
        }
        guard let local = top["local"] as? [String: Any],
              let base64 = local["p12"] as? String,
              let bundle = Data(base64Encoded: base64.filter { !$0.isWhitespace }), !bundle.isEmpty,
              let der = p12(bundle, local["p12-password"] as? String ?? "") else {
            throw NotUsable(reason: "PKCS#12 not readable")
        }
        return try parse(der)
    }

    private static func mergeSswan(_ current: String, _ fetched: String) throws -> String {
        var top = try object(current)
        let newTop = try object(fetched)
        guard var local = top["local"] as? [String: Any],
              let newLocal = newTop["local"] as? [String: Any] else {
            throw NotUsable(reason: "no local section")
        }
        for key in ["p12", "p12-password"] { local[key] = newLocal[key] }
        top["local"] = local
        // Embeds the same client certificate a second time.
        if top["macos_signed_profile"] != nil { top["macos_signed_profile"] = newTop["macos_signed_profile"] }
        guard let data = try? JSONSerialization.data(
            withJSONObject: top, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            throw NotUsable(reason: "merged profile is not usable")
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - DER

    private struct Item {
        let tag: UInt8
        let content: ArraySlice<UInt8>
        let raw: ArraySlice<UInt8>
        var children: [Item]? { CertProfile.items(content) }
    }

    /// All elements that follow each other in `der`; nil when it is cut off.
    private static func items(_ der: ArraySlice<UInt8>) -> [Item]? {
        var result: [Item] = []
        var i = der.startIndex
        while i < der.endIndex {
            let start = i
            guard der.endIndex - i >= 2 else { return nil }
            let tag = der[i]
            var length = Int(der[i + 1])
            i += 2
            if length >= 0x80 {
                let n = length & 0x7f
                guard (1...4).contains(n), der.endIndex - i >= n else { return nil }
                length = der[i..<i + n].reduce(0) { $0 << 8 | Int($1) }
                i += n
            }
            guard der.endIndex - i >= length else { return nil }
            result.append(Item(tag: tag, content: der[i..<i + length], raw: der[start..<i + length]))
            i += length
        }
        return result
    }

    private static func parse(_ der: Data) throws -> ClientCert {
        let bytes = [UInt8](der)
        guard let outer = items(bytes[...])?.first, outer.tag == 0x30, outer.raw.count == bytes.count,
              let parts = outer.children, parts.count == 3,
              var tbs = parts[0].children else {
            throw NotUsable(reason: "certificate not readable")
        }
        if tbs.first?.tag == 0xa0 { tbs.removeFirst() } // version
        // serial, algorithm, issuer, validity, subject, public key, extensions
        guard tbs.count >= 6,
              let validity = tbs[3].children, validity.count == 2, let end = time(validity[1]),
              let spki = tbs[5].children, spki.count == 2, spki[1].tag == 0x03 else {
            throw NotUsable(reason: "certificate not readable")
        }
        var authority: Data?
        for ext in tbs.first(where: { $0.tag == 0xa3 })?.children?.first?.children ?? [] {
            if let f = ext.children, f.count >= 2, Array(f[0].content) == [0x55, 0x1d, 0x23] { // 2.5.29.35
                authority = f.last.map { Data($0.content) }
            }
        }
        return ClientCert(
            der: der, notAfter: end, issuer: Data(tbs[2].raw), authorityKeyID: authority,
            publicKey: Data(spki[1].content.dropFirst()))
    }

    private static func time(_ item: Item) -> Date? {
        let text = String(decoding: item.content, as: UTF8.self)
        let digits = text.dropLast()
        guard text.hasSuffix("Z"), digits.allSatisfy({ ("0"..."9").contains($0) }) else { return nil }
        let full: String
        switch (item.tag, digits.count) {
        case (0x17, 12): full = (digits.prefix(2) < "50" ? "20" : "19") + digits
        case (0x18, 14): full = String(digits)
        default: return nil
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMddHHmmss"
        return f.date(from: full)
    }

    /// The public half stored in an RSA or EC private key, in the form a
    /// certificate has it.
    private static func publicKey(ofPrivateKey der: [UInt8], type: String) -> Data? {
        guard let outer = items(der[...])?.first, outer.raw.count == der.count, let f = outer.children else { return nil }
        switch type {
        case "PRIVATE KEY": // version, algorithm, the key in one of the formats below
            guard f.count >= 3, f[2].tag == 0x04, let oid = f[1].children?.first else { return nil }
            let isRSA = Array(oid.content) == [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01]
            return publicKey(ofPrivateKey: Array(f[2].content), type: isRSA ? "RSA PRIVATE KEY" : "EC PRIVATE KEY")
        case "RSA PRIVATE KEY": // version, modulus, public exponent, six more numbers
            guard f.count >= 9, f.allSatisfy({ $0.tag == 0x02 }) else { return nil }
            let n = Data(f[1].raw) + Data(f[2].raw)
            guard n.count < 0x10000 else { return nil }
            let length: [UInt8] = n.count < 0x80 ? [UInt8(n.count)]
                : n.count < 0x100 ? [0x81, UInt8(n.count)]
                : [0x82, UInt8(n.count >> 8), UInt8(n.count & 0xff)]
            return Data([0x30] + length) + n
        case "EC PRIVATE KEY": // version, number, [0] curve, [1] public point
            guard let point = f.first(where: { $0.tag == 0xa1 })?.children?.first, point.tag == 0x03 else { return nil }
            return Data(point.content.dropFirst())
        default:
            return nil
        }
    }
}
