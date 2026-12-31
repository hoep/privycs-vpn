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
        VStack(alignment: .leading, spacing: 10) {
            // The four protocols read as ONE control rather than four
            // loose text fields: a single bordered container with
            // hairline separators, the way a grouped list looks
            // natively. Four borderless fields stacked in a VStack was
            // the main reason this block looked unfinished.
            VStack(spacing: 0) {
                ForEach(keys, id: \.self) { key in
                    if key != keys.first {
                        Rectangle()
                            .fill(PrivycsColor.outline)
                            .frame(height: 1)
                    }
                    row(key)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(PrivycsColor.surfaceVariant)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(PrivycsColor.outline, lineWidth: 1)
            )

            footer

            if showProbe { probeSection }
        }
    }

    /// One protocol row: brand logo, name, and either a number field or
    /// — for a protocol this platform cannot honour — a plain
    /// explanation where the field would have been.
    @ViewBuilder
    private func row(_ key: String) -> some View {
        let proto = VpnProtocol(rawValue: key)
        let supported = MtuOverride.isSupported(key)
        HStack(alignment: supported ? .center : .firstTextBaseline, spacing: 10) {
            if let p = proto {
                Image(p.assetName)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 16, height: 16)
                    .foregroundStyle(supported ? p.brandColor : PrivycsColor.disconnected)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(label(key))
                    .font(PrivycsFont.inter(14, .medium))
                    .foregroundStyle(supported ? PrivycsColor.onSurface
                                               : PrivycsColor.onSurfaceVariant)
                // The reason sits in the row that raises the question,
                // not in a footnote at the bottom that has to name the
                // protocol again to be understood.
                if !supported {
                    Text(loc("not available on this platform — IPSec runs through the system VPN stack, which exposes no MTU setting"))
                        .font(PrivycsFont.caption2)
                        .foregroundStyle(PrivycsColor.onSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if supported {
                numberField(key)
            } else {
                // No dead input box: something that cannot accept a
                // value should not look like it is waiting for one.
                Image(systemName: "minus.circle")
                    .font(.system(size: 14))
                    .foregroundStyle(PrivycsColor.disconnected)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private func numberField(_ key: String) -> some View {
        let raw = draft(key).trimmingCharacters(in: .whitespaces)
        let bad = !raw.isEmpty && (Int(raw).map { !MtuOverride.isValid($0) } ?? true)
        HStack(spacing: 6) {
            TextField(loc("inherit"), text: Binding(
                get: { draft(key) },
                set: { typed in
                    drafts[key] = String(typed.filter(\.isNumber).prefix(5))
                    commit()
                }
            ), prompt: pvcsPrompt(Text(loc("inherit"))))
            .textFieldStyle(.plain)
            .pvcsPlaceholder(Text(loc("inherit")), when: draft(key).isEmpty, alignment: .trailing)
            .lineLimit(1)
            .font(PrivycsFont.mono(14))
            .multilineTextAlignment(.trailing)
            .autocorrectionDisabled()
            // On macOS this resolves to the no-op shim in
            // PlatformCompat, exactly as in GatewaySettingsView.
            .keyboardType(.numberPad)
            .frame(width: 68)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(PrivycsColor.surface)
            )
            .overlay(
                // The offending field is marked itself. With four of
                // them, a message at the bottom leaves the user to work
                // out which number it meant.
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(bad ? PrivycsColor.error : PrivycsColor.outline, lineWidth: 1)
            )

            Button {
                drafts[key] = ""
                commit()
            } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 14))
            }
            .buttonStyle(.plain)
            .foregroundStyle(PrivycsColor.onSurfaceVariant)
            // Held in the layout when empty so the numbers do not jump
            // sideways as a field is cleared.
            .opacity(raw.isEmpty ? 0 : 1)
            .disabled(raw.isEmpty)
        }
    }

    /// One line, not three. The range is the actionable part, so it is
    /// what the footer carries; the IPSec reason moved into its row.
    @ViewBuilder
    private var footer: some View {
        if anyOutOfRange {
            Text(String(format: loc("Value must be between %d and %d. Out-of-range entries are ignored."),
                        MtuOverride.min, MtuOverride.max))
                .font(PrivycsFont.caption2)
                .foregroundStyle(PrivycsColor.error)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(String(format: loc("%d–%d · empty inherits the server's value"),
                        MtuOverride.min, MtuOverride.max))
                .font(PrivycsFont.caption2)
                .foregroundStyle(PrivycsColor.onSurfaceVariant)
        }
    }

    @ViewBuilder
    private var probeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    Task { await runProbe() }
                } label: {
                    if probing {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(loc("Measuring…")).font(PrivycsFont.caption)
                        }
                    } else {
                        Label(loc("Detect MTU"), systemImage: "ruler").font(PrivycsFont.caption)
                    }
                }
                .buttonStyle(.bordered)
                .tint(PrivycsColor.accent)
                .disabled(probing || !connected || activeProtocol == nil)

                if !connected {
                    Text(loc("Connect first — the measurement runs through the live tunnel."))
                        .font(PrivycsFont.caption2)
                        .foregroundStyle(PrivycsColor.onSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let r = probeResult { resultCard(r) }
        }
    }

    /// The outcome as one tinted card, so a measurement reads as an
    /// answer rather than as more grey caption text under the fields.
    @ViewBuilder
    private func resultCard(_ r: MtuProbe.Result) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: r.success ? "checkmark.circle.fill"
                                            : "exclamationmark.triangle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(r.success ? PrivycsColor.connected : PrivycsColor.error)
                if r.success {
                    Text(String(format: loc("Largest packet that passes: %d bytes (measured through %@)."),
                                r.mtu, label(r.protocolKey)))
                        .font(PrivycsFont.caption2)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(MtuField.reasonText(r.reason))
                        .font(PrivycsFont.caption2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if r.success, r.limitedByInterface {
                Text(loc("This is the current tunnel MTU, so the path may well carry more. Raise the value and measure again to find the ceiling."))
                    .font(PrivycsFont.caption2)
                    .foregroundStyle(PrivycsColor.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if r.success, MtuOverride.isSupported(r.protocolKey) {
                Button(String(format: loc("Use %d for %@"), r.mtu, label(r.protocolKey))) {
                    drafts[r.protocolKey] = String(r.mtu)
                    commit()
                }
                .font(PrivycsFont.caption)
                .buttonStyle(.bordered)
                .tint(PrivycsColor.accent)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill((r.success ? PrivycsColor.connected : PrivycsColor.error).opacity(0.10))
        )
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
