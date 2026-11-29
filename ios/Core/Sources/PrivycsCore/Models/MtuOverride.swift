import Foundation

/// Per-protocol MTU override: validation, and the config-text patches
/// that carry the value into each tunnel bridge.
///
/// Why the unit of override is (scope, protocol) rather than one
/// number per connection: MTU is a property of path AND encapsulation.
/// WireGuard costs roughly 60-80 bytes, OpenVPN 69 and up, IPSec
/// anywhere from 73 to well past 100 depending on the negotiated
/// cipher. One number per connection would therefore be wrong for
/// three of the four protocols; one per config would mean maintaining
/// the same value four times for four endpoints of the same gateway.
///
/// Deliberately mirrors the desktop's `mtu_override.go` and Android's
/// `MtuOverride.kt` — same bounds, same resolution chain
/// (pool > connection > global), same patch strategy. If you change
/// one, look at the other two.
public enum MtuOverride {

    /// Accepted bounds.
    ///
    /// The lower bound is not a matter of taste: 1280 is the minimum
    /// link MTU IPv6 mandates (RFC 8200 §5). Below it IPv6 does not
    /// degrade, it stops working. The upper bound is the Ethernet
    /// payload — a tunnel MTU above the underlying link can only
    /// produce fragmentation or a blackhole, and every value above
    /// 1500 we have ever seen in a support log was a typo.
    public static let min = 1280
    public static let max = 1500

    /// Protocol keys an override map may carry, in display order.
    public static let protocols = ["amneziawg", "wireguard", "openvpn", "ipsec"]

    /// Whether a value is one we are willing to pin. Zero is NOT valid
    /// — it is the sentinel for "inherit / don't touch" and must never
    /// reach a patch function.
    public static func isValid(_ v: Int) -> Bool { v >= min && v <= max }

    /// Cleans a map: unknown protocol keys dropped, zero and
    /// out-of-range values dropped. Out-of-range values are dropped
    /// rather than clamped, because clamping hides typos and a
    /// silently altered number is the last thing you want in a field
    /// people use to debug.
    ///
    /// Applied on decode as well as on input, because a cross-platform
    /// backup restore (or an older build, or a hand edit) reaches the
    /// same storage without passing our input validation.
    public static func normalize(_ m: [String: Int]?) -> [String: Int] {
        guard let m, !m.isEmpty else { return [:] }
        var out: [String: Int] = [:]
        for (rawKey, v) in m {
            let key = rawKey.trimmingCharacters(in: .whitespaces).lowercased()
            guard protocols.contains(key), isValid(v) else { continue }
            out[key] = v
        }
        return out
    }

    /// Whether an MTU override can take effect for this protocol on
    /// Apple platforms.
    ///
    /// WireGuard, AmneziaWG and OpenVPN work: the value reaches
    /// `NEPacketTunnelNetworkSettings.mtu`, directly or through
    /// WireGuardKit's interface MTU.
    ///
    /// IPSec does NOT, and cannot. IKEv2 runs through
    /// `NEVPNProtocolIKEv2`, a system-managed tunnel with no
    /// packet-tunnel provider — there is no object an MTU could hang
    /// on. That is not a gap in our code; Apple exposes nothing to
    /// set. The UI must therefore disable the field rather than accept
    /// a value and quietly ignore it.
    public static func isSupported(_ protocolKey: String) -> Bool {
        protocolKey != "ipsec"
    }

    /// Protocol key for a `VpnProtocol` value.
    public static func key(for protocol: VpnProtocol) -> String {
        `protocol`.rawValue
    }

    /// Resolves the pinned MTU for one protocol from the three scopes,
    /// or 0 for "leave it alone".
    ///
    /// Priority, most specific first — identical to the desktop's
    /// `resolveMTUOverride` and Android's `resolveMtuOverride`:
    ///   1. the active pool's map
    ///   2. the active connection's map
    ///   3. the global settings map
    ///   4. 0 — the server's own value or the OS default stands
    ///
    /// Zero means INHERIT rather than "use 1420": returning a default
    /// here would silently overwrite a gateway-supplied MTU on every
    /// connect, which is the opposite of what an override is for.
    public static func resolve(
        protocolKey: String,
        pool: [String: Int]? = nil,
        connection: [String: Int]? = nil,
        global: [String: Int]? = nil
    ) -> Int {
        if let v = pool?[protocolKey], isValid(v) { return v }
        if let v = connection?[protocolKey], isValid(v) { return v }
        if let v = global?[protocolKey], isValid(v) { return v }
        return 0
    }

    /// Replaces (or inserts) the MTU line in a WireGuard/AmneziaWG
    /// config's `[Interface]` section. WireGuardKit's
    /// `TunnelConfiguration` parses it into `interface.mtu`, which the
    /// adapter puts on the tunnel's network settings.
    ///
    /// Returns the config unchanged when `mtu` is not pinnable or the
    /// config has no `[Interface]` section.
    public static func patchWireGuard(_ configContent: String, mtu: Int) -> String {
        guard isValid(mtu) else { return configContent }
        let newLine = "MTU = \(mtu)"
        var lines = configContent.components(separatedBy: "\n")
        var interfaceStart = -1
        var interfaceEnd = lines.count
        for (i, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased() == "[interface]" {
                interfaceStart = i
            } else if interfaceStart >= 0 && trimmed.hasPrefix("[") {
                interfaceEnd = i
                break
            }
        }
        guard interfaceStart >= 0 else { return configContent }

        // Match the whole key, not a prefix: "MTUFoo = 9" is not an
        // MTU line and must survive untouched.
        for i in (interfaceStart + 1)..<interfaceEnd {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            guard trimmed.contains("=") else { continue }
            let key = trimmed.components(separatedBy: "=")[0]
                .trimmingCharacters(in: .whitespaces)
            if key.lowercased() == "mtu" {
                lines[i] = newLine
                return lines.joined(separator: "\n")
            }
        }
        lines.insert(newLine, at: interfaceEnd)
        return lines.joined(separator: "\n")
    }

    /// Pins the tunnel MTU in an OpenVPN profile.
    ///
    /// Three things have to happen, and leaving any one out makes the
    /// override look like it "sometimes works":
    ///
    ///  1. Strip `tun-mtu` / `link-mtu` the profile already carries.
    ///     OpenVPN takes the LAST occurrence of most options, so
    ///     merely prepending ours would lose to a `tun-mtu` further
    ///     down the file.
    ///  2. `pull-filter ignore "tun-mtu"`, so a server that pushes
    ///     `tun-mtu` cannot override the local value at connect time.
    ///     Same mechanism the DNS override already relies on.
    ///  3. Emit our `tun-mtu`.
    ///
    /// Deliberately NO `mssfix`. Its argument changed meaning across
    /// OpenVPN versions (plain `mssfix N` is link-MTU based; the
    /// `mssfix N mtu` form that means tun-MTU only exists in 2.6+), so
    /// emitting it would either be wrong on old clients or a hard
    /// parse error on them. And it is unnecessary: mssfix clamps MSS
    /// for FORWARDED traffic, while a VPN client originates its own
    /// connections, and for those the local TCP stack derives MSS from
    /// the tun interface MTU we just set.
    public static func patchOpenVPN(_ configContent: String, mtu: Int) -> String {
        guard isValid(mtu) else { return configContent }
        let kept = configContent.components(separatedBy: "\n").filter { line in
            let first = line.trimmingCharacters(in: .whitespaces)
                .components(separatedBy: .whitespaces)
                .first(where: { !$0.isEmpty })?
                .replacingOccurrences(of: "--", with: "")
                .lowercased()
            return first != "tun-mtu" && first != "link-mtu"
        }
        return "pull-filter ignore \"tun-mtu\"\ntun-mtu \(mtu)\n"
            + kept.joined(separator: "\n")
    }
}
