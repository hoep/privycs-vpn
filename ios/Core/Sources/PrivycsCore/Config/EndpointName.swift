import Foundation

/// The server as the Connect screen names it: by the host name of the profile,
/// for every protocol, and not by the address it was resolved to.
public enum EndpointName {
    /// From the details of the OpenVPN core's CONNECTED event, which are
    /// "[user@]host:port (address) via …". With several servers in the profile
    /// this is the one that answered.
    public static func fromOpenVPN(connected info: String) -> String? {
        guard let end = info.range(of: ") via "),
              let address = info.range(of: " (", options: .backwards, range: info.startIndex..<end.lowerBound)
        else { return nil }
        let server = info[..<address.lowerBound].split(separator: "@").last.map(String.init) ?? ""
        return server.isEmpty ? nil : server
    }

    /// An IPSec profile can hold the server's address and, as its identity, the
    /// host name.
    public static func ipsec(address: String, identity: String?) -> String {
        guard isNumeric(address), let identity, identity.contains("."),
              !identity.contains(where: { "=@/:%* ".contains($0) }), !isNumeric(identity) else { return address }
        return identity
    }

    static func isNumeric(_ host: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        return inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1
    }
}
