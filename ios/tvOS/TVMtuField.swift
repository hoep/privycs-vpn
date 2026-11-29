import SwiftUI
import PrivycsCore

/// Per-protocol MTU override editor for tvOS.
///
/// A separate view from the iOS `MtuField` rather than a shared one:
/// the tvOS target compiles only `tvOS/` sources, and the iOS component
/// leans on `PrivycsFont` / `PrivycsColor` / `PlatformCompat`, none of
/// which are in this target. The same split already exists for the DNS
/// editor. What matters — validation, the resolution chain, the probe —
/// lives in `PrivycsCore` and is genuinely shared; only the pixels
/// differ.
///
/// Only the two protocols tvOS can actually run are offered.
/// `TVTunnelController.connect` rejects OpenVPN and IPSec outright, so
/// a field for them would invite a value that could never take effect.
/// The stored map keeps the same shape as on the other platforms, so a
/// backup still round-trips every protocol.
struct TVMtuField: View {
    @Binding var value: [String: Int]
    var onCommit: () -> Void = {}
    /// Whether a tunnel is up. Measuring without one would describe the
    /// Ethernet/Wi-Fi link rather than the VPN.
    var connected: Bool = false
    var activeProtocol: VpnProtocol?

    private static let keys = ["amneziawg", "wireguard"]
    private static let labels = ["amneziawg": "AmneziaWG", "wireguard": "WireGuard"]

    /// Raw text per protocol, so a half-typed "13" is not thrown away as
    /// out of range while the user is still turning it in on the remote.
    @State private var drafts: [String: String] = [:]
    @State private var probing = false
    @State private var probeResult: MtuProbe.Result?

    private func draft(_ key: String) -> String {
        if let d = drafts[key] { return d }
        if let v = value[key], v > 0 { return String(v) }
        return ""
    }

    private var anyOutOfRange: Bool {
        TVMtuField.keys.contains { key in
            let raw = draft(key).trimmingCharacters(in: .whitespaces)
            guard !raw.isEmpty else { return false }
            guard let n = Int(raw) else { return true }
            return !MtuOverride.isValid(n)
        }
    }

    /// Rebuilds the bound map. Only in-range integers survive; an
    /// out-of-range entry is omitted, which reads as inherit. Nothing is
    /// clamped — a silently altered number is the last thing you want in
    /// a field people use to debug.
    private func commit() {
        var out: [String: Int] = [:]
        for key in MtuOverride.protocols {
            let raw = draft(key).trimmingCharacters(in: .whitespaces)
            guard !raw.isEmpty, let n = Int(raw), MtuOverride.isValid(n) else { continue }
            out[key] = n
        }
        // Protocols this platform does not edit keep whatever the stored
        // map already had, so editing on a TV cannot wipe the OpenVPN or
        // IPSec value a phone set.
        for key in MtuOverride.protocols where !TVMtuField.keys.contains(key) {
            if let existing = value[key], MtuOverride.isValid(existing) { out[key] = existing }
        }
        value = out
        onCommit()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(TVMtuField.keys, id: \.self) { key in
                HStack(spacing: 16) {
                    Text(TVMtuField.labels[key] ?? key)
                        .font(TVFont.sans(20, .semibold))
                        .frame(width: 170, alignment: .leading)
                        .foregroundStyle(TVColor.onSurfaceVariant)
                    TextField(loc("tv.settings.mtu_inherit"), text: Binding(
                        get: { draft(key) },
                        set: { raw in
                            drafts[key] = String(raw.filter(\.isNumber).prefix(5))
                            commit()
                        }
                    ))
                    .font(TVFont.mono(21))
                }
            }

            Text(anyOutOfRange
                 ? String(format: loc("tv.settings.mtu_out_of_range"), MtuOverride.min, MtuOverride.max)
                 : String(format: loc("tv.settings.mtu_range"), MtuOverride.min, MtuOverride.max))
                .font(TVFont.sans(16))
                .foregroundStyle(anyOutOfRange ? TVColor.error : TVColor.onSurfaceVariant)

            HStack(spacing: 16) {
                TVActionButton(
                    title: probing ? loc("tv.settings.mtu_probing") : loc("tv.settings.mtu_detect"),
                    icon: "ruler",
                    action: { Task { await runProbe() } }
                )
                .disabled(probing || !connected || activeProtocol == nil)

                if !connected {
                    Text(loc("tv.settings.mtu_needs_connection"))
                        .font(TVFont.sans(16))
                        .foregroundStyle(TVColor.onSurfaceVariant)
                }
            }

            if let r = probeResult {
                if r.success {
                    Text(String(format: loc("tv.settings.mtu_result"), r.mtu,
                                TVMtuField.labels[r.protocolKey] ?? r.protocolKey))
                        .font(TVFont.sans(17))
                    if r.limitedByInterface {
                        Text(loc("tv.settings.mtu_limited"))
                            .font(TVFont.sans(16)).foregroundStyle(TVColor.teal)
                    }
                    TVActionButton(
                        title: String(format: loc("tv.settings.mtu_apply"), r.mtu),
                        icon: "checkmark.circle",
                        action: {
                            drafts[r.protocolKey] = String(r.mtu)
                            commit()
                        }
                    )
                } else {
                    Text(reasonText(r.reason))
                        .font(TVFont.sans(16)).foregroundStyle(TVColor.error)
                }
            }
        }
    }

    private func runProbe() async {
        guard let proto = activeProtocol else { return }
        probing = true
        probeResult = nil
        defer { probing = false }
        // 1.1.1.1 — the same default the tunnel-health monitor uses, so
        // the probe measures the path the health check relies on.
        probeResult = await MtuProbe.probe(target: "1.1.1.1", protocolKey: proto.rawValue)
    }

    /// The probe returns stable keys rather than sentences, so the
    /// user-visible text comes from the catalog like everything else.
    private func reasonText(_ reason: String) -> String {
        switch reason {
        case "mtu_probe_not_connected":      return loc("tv.settings.mtu_err_not_connected")
        case "mtu_probe_no_response":        return loc("tv.settings.mtu_err_no_response")
        case "mtu_probe_below_interface_mtu": return loc("tv.settings.mtu_err_below_min")
        case "mtu_probe_target_not_ip":      return loc("tv.settings.mtu_err_target")
        case "mtu_probe_df_unsupported":     return loc("tv.settings.mtu_err_df")
        default:                             return loc("tv.settings.mtu_err_failed")
        }
    }
}
