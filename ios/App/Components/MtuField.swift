import SwiftUI
import Foundation
import PrivycsCore

/// Per-protocol MTU override editor, shared by the global setting, the
/// per-connection sheet and the per-pool sheet. All three scopes edit
/// the same shape and feed the same resolution chain
/// (pool → connection → global), so they must behave identically —
/// hence one component rather than three forms.
///
/// Two details that are deliberate rather than incidental:
///
///  * An empty field means INHERIT, not 1420. The connect path leaves
///    the configuration untouched for an absent value, so the
///    gateway's own MTU (or the OS default) still wins. That is why
///    the placeholder says inherit and why clearing a field is a
///    first-class action.
///
///  * IPSec is shown disabled with the reason spelled out. It is not
///    an omission: IKEv2 runs through `NEVPNProtocolIKEv2`, a
///    system-managed tunnel with no packet-tunnel provider and
///    therefore no MTU surface at all. A field that silently did
///    nothing would be worse than a field that explains itself.
struct MtuField: View {
    @Binding var value: [String: Int]
    /// Called whenever an accepted value changes, so the caller can persist.
    var onCommit: () -> Void = {}
    /// Whether to offer the "Detect MTU" control.
    var showProbe: Bool = false
    /// Whether a tunnel is up. Measuring without one would describe the
    /// physical link rather than the VPN, so the control is disabled.
    var connected: Bool = false
    /// The protocol currently carrying the tunnel — what a measurement
    /// would apply to.
    var activeProtocol: VpnProtocol?
    /// Restrict the editor to these protocol keys. tvOS passes the two
    /// it can actually run; nil shows all four.
    var protocolFilter: [String]?

    /// Raw per-protocol text, so a half-typed "13" is not discarded as
    /// out of range on every keystroke while the user is still typing.
    @State private var drafts: [String: String] = [:]
    @State private var probing = false
    @State private var probeResult: MtuProbe.Result?

    /// Brand names, not translatable strings — they read identically in
    /// all six locales.
    private static let labels: [String: String] = [
        "amneziawg": "AmneziaWG",
        "wireguard": "WireGuard",
        "openvpn": "OpenVPN",
        "ipsec": "IPSec",
    ]

    private var keys: [String] {
        guard let f = protocolFilter else { return MtuOverride.protocols }
        return MtuOverride.protocols.filter { f.contains($0) }
    }

    private func label(_ key: String) -> String { MtuField.labels[key] ?? key }

    private func draft(_ key: String) -> String {
        if let d = drafts[key] { return d }
        if let v = value[key], v > 0 { return String(v) }
        return ""
    }

    private var anyOutOfRange: Bool {
        keys.contains { key in
            let raw = draft(key).trimmingCharacters(in: .whitespaces)
            guard !raw.isEmpty else { return false }
            guard let n = Int(raw) else { return true }
            return !MtuOverride.isValid(n)
        }
    }

    /// Rebuilds the bound map from the drafts. Only in-range integers
    /// survive; an out-of-range entry is omitted, which reads as
    /// inherit. The red hint tells the user their number was not
    /// accepted, so nothing is lost silently — and nothing is clamped,
    /// because a silently altered number is the last thing you want in
    /// a field people use to debug.
    private func commit() {
        var out: [String: Int] = [:]
        for key in MtuOverride.protocols {
            let raw = draft(key).trimmingCharacters(in: .whitespaces)
            guard !raw.isEmpty, let n = Int(raw), MtuOverride.isValid(n) else { continue }
            out[key] = n
        }
        value = out
        onCommit()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(keys, id: \.self) { key in
                HStack(spacing: 8) {
                    Text(label(key))
                        .font(.caption)
                        .frame(width: 96, alignment: .leading)
                        .foregroundStyle(MtuOverride.isSupported(key) ? .primary : .secondary)
                    TextField(loc("inherit"), text: Binding(
                        get: { draft(key) },
                        set: { raw in
                            drafts[key] = String(raw.filter(\.isNumber).prefix(5))
                            commit()
                        }
                    ))
                    .font(PrivycsFont.mono(14))
                    .autocorrectionDisabled()
                    .disabled(!MtuOverride.isSupported(key))
                    // On macOS this resolves to the no-op shim in
                    // PlatformCompat, exactly as in GatewaySettingsView.
                    .keyboardType(.numberPad)
                    if !draft(key).isEmpty {
                        Button {
                            drafts[key] = ""
                            commit()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Why a protocol is unavailable, listed once below the rows
            // rather than repeated per row.
            ForEach(keys.filter { !MtuOverride.isSupported($0) }, id: \.self) { key in
                Text("\(label(key)): \(loc("not available on this platform — IPSec runs through the system VPN stack, which exposes no MTU setting"))")
                    .font(.caption2)
                    .foregroundStyle(PrivycsColor.warning)
            }

            if anyOutOfRange {
                Text(String(format: loc("Value must be between %d and %d. Out-of-range entries are ignored."),
                            MtuOverride.min, MtuOverride.max))
                    .font(.caption2)
                    .foregroundStyle(PrivycsColor.error)
            } else {
                Text(String(format: loc("Leave empty to inherit. Accepted range %d–%d. A value applies to every config of that protocol."),
                            MtuOverride.min, MtuOverride.max))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if showProbe {
                Divider().padding(.vertical, 2)
                HStack(spacing: 10) {
                    Button {
                        Task { await runProbe() }
                    } label: {
                        if probing {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label(loc("Detect MTU"), systemImage: "ruler").font(.caption)
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(probing || !connected || activeProtocol == nil)

                    if !connected {
                        Text(loc("Connect first — the measurement runs through the live tunnel."))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }

                if let r = probeResult {
                    if r.success {
                        Text(String(format: loc("Largest packet that passes: %d bytes (measured through %@)."),
                                    r.mtu, label(r.protocolKey)))
                            .font(.caption2)
                        if r.limitedByInterface {
                            Text(loc("This is the current tunnel MTU, so the path may well carry more. Raise the value and measure again to find the ceiling."))
                                .font(.caption2).foregroundStyle(PrivycsColor.warning)
                        }
                        if MtuOverride.isSupported(r.protocolKey) {
                            Button(String(format: loc("Use %d for %@"), r.mtu, label(r.protocolKey))) {
                                drafts[r.protocolKey] = String(r.mtu)
                                commit()
                            }
                            .font(.caption)
                            .buttonStyle(.borderedProminent)
                        }
                    } else {
                        Text(MtuField.reasonText(r.reason))
                            .font(.caption2).foregroundStyle(PrivycsColor.error)
                    }
                }
            }
        }
    }

    private func runProbe() async {
        guard let proto = activeProtocol else { return }
        probing = true
        probeResult = nil
        defer { probing = false }
        // 1.1.1.1 is the same default the tunnel-health monitor uses,
        // so the probe measures the path the health check relies on.
        probeResult = await MtuProbe.probe(target: "1.1.1.1", protocolKey: proto.rawValue)
    }

    /// Maps a probe reason key to localised text. The probe returns
    /// stable keys rather than sentences, so every user-visible string
    /// goes through the locale catalog.
    static func reasonText(_ reason: String) -> String {
        switch reason {
        case "mtu_probe_not_connected":
            return loc("No tunnel is up. Connect first — otherwise the measurement would describe your physical link, not the VPN.")
        case "mtu_probe_no_response":
            return loc("No reply even at the smallest size. The target may be unreachable or filtering ICMP.")
        case "mtu_probe_below_interface_mtu":
            return loc("The tunnel interface MTU is already below the IPv6 minimum of 1280, so there is nothing to measure.")
        case "mtu_probe_target_not_ip":
            return loc("The probe target must be an IP address, not a hostname.")
        case "mtu_probe_df_unsupported":
            return loc("Measurement is not possible on this device — the system split the probe packets instead of refusing them, so any number would be invented. Please enter the value by hand.")
        default:
            return loc("The measurement could not be started.")
        }
    }
}
