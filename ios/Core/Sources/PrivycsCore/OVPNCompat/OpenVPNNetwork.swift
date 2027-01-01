import Foundation

/// The network settings an OpenVPN server has asked for, as reported by
/// ThirdParty/OpenVPNCore.
public struct OpenVPNNetwork: Decodable, Equatable, Sendable {
    public struct Address: Decodable, Hashable, Sendable {
        public var address: String
        public var prefix: Int
        public var ipv6: Bool

        public init(_ address: String, _ prefix: Int, ipv6: Bool = false) {
            self.address = address
            self.prefix = prefix
            self.ipv6 = ipv6
        }

        /// The network the address is in, e.g. 10.8.0.0/24 for 10.8.0.2/24.
        public var network: Address {
            let length = ipv6 ? 16 : 4
            var bytes = [UInt8](repeating: 0, count: length)
            let family = ipv6 ? AF_INET6 : AF_INET
            guard inet_pton(family, address, &bytes) == 1 else { return self }
            for i in 0..<length {
                let bits = min(8, max(0, prefix - i * 8))
                bytes[i] &= UInt8(truncatingIfNeeded: 0xFF00 >> bits)
            }
            var text = [CChar](repeating: 0, count: 64)
            guard inet_ntop(family, bytes, &text, 64) != nil else { return self }
            return Address(String(cString: text), prefix, ipv6: ipv6)
        }

        /// IPv4 only.
        public var mask: String {
            let bits = prefix == 0 ? 0 : UInt32.max << UInt32(32 - min(32, max(0, prefix)))
            return [24, 16, 8, 0].map { String(bits >> UInt32($0) & 0xFF) }.joined(separator: ".")
        }
    }

    public struct Proxy: Decodable, Equatable, Sendable {
        public var host: String
        public var port: Int
    }

    public var remote: String
    public var addresses: [Address]
    public var routes: [Address]
    public var excludedRoutes: [Address]
    public var defaultRoute4: Bool
    public var defaultRoute6: Bool
    public var block4: Bool
    public var block6: Bool
    public var dns: [String]
    public var searchDomains: [String]
    public var splitDomains: [String]
    public var mtu: Int
    public var proxyBypass: [String]
    public var proxyConfigURL: String?
    public var httpProxy: Proxy?
    public var httpsProxy: Proxy?

    public init(json: String) throws {
        self = try JSONDecoder().decode(Self.self, from: Data(json.utf8))
    }

    public func addresses(ipv6: Bool) -> [Address] { addresses.filter { $0.ipv6 == ipv6 } }

    /// What goes into the tunnel: everything, or the networks the server named
    /// and the tunnel's own.
    public func included(ipv6: Bool) -> [Address] {
        if ipv6 ? defaultRoute6 : defaultRoute4 { return [Address(ipv6 ? "::" : "0.0.0.0", 0, ipv6: ipv6)] }
        var seen = Set<Address>()
        return (addresses(ipv6: ipv6).map(\.network) + routes.filter { $0.ipv6 == ipv6 }).filter { seen.insert($0).inserted }
    }

    public func excluded(ipv6: Bool) -> [Address] { excludedRoutes.filter { $0.ipv6 == ipv6 } }

    /// The server gives no address of this family, and its traffic must not go
    /// around the tunnel: the profile blocks it, or everything else is in the
    /// tunnel and the kill switch is on.
    public func mustBlock(ipv6: Bool, killSwitch: Bool) -> Bool {
        guard addresses(ipv6: ipv6).isEmpty else { return false }
        return (ipv6 ? block6 : block4) || (killSwitch && (ipv6 ? defaultRoute4 : defaultRoute6))
    }

    /// Domains the tunnel's DNS servers answer for; "" means all.
    public var matchDomains: [String] { splitDomains.isEmpty ? [""] : splitDomains }
}

/// Why OpenVPN has given up, in a form the app can translate.
public enum OpenVPNFault: String, Equatable, Sendable {
    /// The server offers outdated encryption only, such as Blowfish.
    case weakCipher = "cipher"
    /// The server's certificate uses a short key or an outdated signature.
    case weakCertificate = "certificate"
    /// The server's certificate does not fit the profile, or has expired.
    case untrustedServer = "untrusted"

    private static let prefix = "openvpn_fault:"

    public var errorText: String { Self.prefix + rawValue }

    public init?(fromError text: String) {
        guard let r = text.range(of: Self.prefix) else { return nil }
        self.init(rawValue: String(text[r.upperBound...].prefix { $0.isLetter }))
    }

    /// From the name and details of a fatal event of the core.
    public init?(event: String, info: String) {
        switch event {
        case "AUTH_FAILED" where info.localizedCaseInsensitiveContains("cipher"): self = .weakCipher
        case "SSL_CA_MD_TOO_WEAK", "SSL_CA_KEY_TOO_SMALL", "TLS_SIGALG_DISALLOWED_OR_UNSUPPORTED": self = .weakCertificate
        case "CERT_VERIFY_FAIL": self = info.contains("too weak") || info.contains("too small") ? .weakCertificate : .untrustedServer
        default: return nil
        }
    }
}
