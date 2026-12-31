import Foundation

/// Single source of truth for the `NETunnelProviderProtocol.providerConfiguration`
/// dictionary the packet-tunnel extension reads. Both the main app
/// (`VPNTunnelManager`) and the home-screen widget's in-place protocol-switch
/// intent build the dict through this, so the key contract can never drift
/// between the two call sites.
///
/// Pure Foundation (no NetworkExtension import) so PrivycsCore keeps building
/// + unit-testing on Linux; the caller wraps the returned dict in an
/// `NETunnelProviderProtocol` on Apple platforms.
public enum TunnelProviderConfig {
    /// The packet-tunnel extension inside the running app. The Mac App Store app
    /// has its own bundle id (com.privycs.macvpn), so this must not be a fixed
    /// string: with the wrong one the system finds no extension and no tunnel
    /// ever starts. Only valid in the app itself, not in a widget.
    public static var bundleIdentifier: String {
        (Bundle.main.bundleIdentifier ?? "com.privycs.vpn") + ".tunnel"
    }

    /// Build the provider-configuration dictionary. `killSwitch` is bridged as
    /// an NSNumber-compatible Bool; all others are Strings.
    public static func make(
        protocolRaw: String,
        configContent: String,
        connectionId: String,
        configId: String,
        dnsOverride: String,
        killSwitch: Bool,
        mtuOverride: Int = 0,
        loginNotice: String = ""
    ) -> [String: Any] {
        var dict: [String: Any] = [
            "protocol": protocolRaw,
            "config_content": configContent,
            "connection_id": connectionId,
            "config_id": configId,
            "dns_override": dnsOverride,
            "killSwitch": killSwitch,
        ]
        // Only present when the user actually pinned a value. Absent
        // means INHERIT: the bridge then leaves the config untouched,
        // so the gateway's own MTU (or the OS default) still wins.
        // Writing a 0 instead would be harmless but would also show up
        // in every saved VPN profile for no reason.
        if MtuOverride.isValid(mtuOverride) {
            dict["mtu_override"] = mtuOverride
        }
        // Translated here because the extension has no translations. Shown when
        // on-demand needs OpenVPN credentials.
        if !loginNotice.isEmpty { dict["login_notice"] = loginNotice }
        return dict
    }

    /// Protocols the widget can switch to in place. Since v1.1.5.8 the app
    /// pre-creates a READY-TO-START manager per protocol (PTP: one
    /// NETunnelProviderManager each; IPSec: the shared NEVPNManager slot loaded
    /// with this connection's profile), so the widget switches by stop+start —
    /// no reconfigure (which the widget extension can't do reliably). All four
    /// protocols are now in-place switchable.
    public static func isInPlaceSwitchable(_ protocolRaw: String) -> Bool {
        protocolRaw == "wireguard" || protocolRaw == "amneziawg"
            || protocolRaw == "openvpn" || protocolRaw == "ipsec"
    }

    /// Human label for a protocol (used in the per-protocol manager name).
    public static func protocolLabel(_ raw: String) -> String {
        switch raw {
        case "wireguard": return "WireGuard"
        case "amneziawg": return "AmneziaWG"
        case "openvpn":   return "OpenVPN"
        case "ipsec":     return "IPSec"
        default:          return raw
        }
    }

    /// localizedDescription for the per-protocol PTP manager of a connection.
    /// The app creates ONE manager per (connection, PTP-protocol) so the widget
    /// can switch by stop+start instead of reconfiguring. App + widget MUST agree
    /// on this exact string. IPSec is NOT here — it uses the shared NEVPNManager
    /// slot, identified by the bare connection name.
    public static func ptpManagerName(connectionName: String, protocolRaw: String) -> String {
        "\(connectionName) · \(protocolLabel(protocolRaw))"
    }
}
