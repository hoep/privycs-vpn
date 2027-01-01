import SwiftUI
import PrivycsCore

/// Main Connect screen — port of the Android ConnectScreen.
/// Big glow-ring connect button, status pill, target picker
/// (connections + pools), multi-config protocol picker, live transfer
/// stats with sparklines, connection-detail rows, tunnel-health pill.
struct ConnectionView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.locale) private var locale
    @State private var showPicker = false
    @State private var showConfigSheet = false
    /// Protocol whose config group the picker sheet shows. nil = every config
    /// (legacy/full list). Set by the pill row so the sheet lists only the
    /// tapped protocol's configs — Android's openPickerProtocol.
    @State private var pickerProtocol: VpnProtocol? = nil
    /// When the Smart Decision Engine is active it owns protocol selection, so
    /// the manual protocol pills are disabled. [v1.0.9]
    @AppStorage("auto_protocol_selection") private var autoProtocolSelection = false
    @State private var showPauseSheet = false

    private var status: VpnStatus { appState.status }

    var body: some View {
        AdaptiveNavStack {
            ZStack {
                PrivycsColor.background.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 14) {
                        if appState.connections.isEmpty && appState.pools.isEmpty {
                            welcomeView
                        } else {
                            targetPicker
                                .padding(.top, 8)

                            ConnectButton(
                                connected: status.connected,
                                connecting: appState.connecting,
                                // Idle: show the protocol that would actually
                                // start (matches the pill / pool), not a stale
                                // value. Connected: the live active protocol.
                                activeProtocol: appState.displayProtocol,
                                onTap: { Task { await appState.toggleConnection() } }
                            )
                            .padding(.vertical, 4)

                            pauseSection

                            if status.connected {
                                // Uptime — monospace line right under the button,
                                // analog Android ConnectScreen (not buried in the
                                // detail panel).
                                if status.uptime > 0 {
                                    Text(formatUptime(status.uptime))
                                        .font(PrivycsFont.mono(16, .medium))
                                        .foregroundStyle(PrivycsColor.onSurface)
                                }
                                if let pool = appState.activePool {
                                    PoolIndicatorCard(
                                        poolName: pool.name,
                                        policy: pool.policy,
                                        memberName: appState.activePoolMember?.name ?? "",
                                        memberCountry: appState.activePoolMember?.country ?? "",
                                        nextRotationAt: appState.nextRotationAt,
                                        onRotateNow: { Task { await appState.rotatePool() } }
                                    )
                                }
                            }
                            // Also while disconnected, to pick the protocol
                            // before connecting (Android + desktop parity).
                            if showProtocolPills { protocolBadgeRow }
                            if status.connected {
                                locationLine
                                statsRow
                                connectionDetails
                                // Real tunnel-health pill — driven by the
                                // reachability monitor (TunnelHealthService),
                                // nil while probing/disabled so it stays hidden.
                                if let health = appState.tunnelHealth {
                                    TunnelHealthPill(health: health)
                                }
                            }

                            UpdateHintCard()
                            CertNoticesView(notices: appState.certNotices)
                            if let err = appState.connectError ?? (status.error.isEmpty ? nil : status.error) {
                                errorCard(CertRenewal.readable(err))
                            }
                        }
                        Spacer(minLength: 12)
                    }
                    .padding(.horizontal, 20)
                    .frame(maxWidth: .infinity)
                }
            }
            .navigationTitle(loc("app.title"))
            .navigationBarTitleDisplayMode(.inline)
        }
        .sheet(isPresented: $showConfigSheet) {
            MultiConfigPickerSheet(filterProtocol: pickerProtocol)
                .environmentObject(appState)
        }
        .sheet(isPresented: $showPauseSheet) {
            ManualPauseSheet().environmentObject(appState)
        }
    }

    // MARK: Pause / resume

    /// When connected: a Pause button. When paused (tunnel down, timer
    /// running): a banner with a live countdown + Resume. (Android parity.)
    @ViewBuilder private var pauseSection: some View {
        if appState.isPaused {
            VStack(spacing: 8) {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Label(pausedLabel, systemImage: "pause.circle.fill")
                        .font(PrivycsFont.ui(14, .medium))
                        .foregroundStyle(PrivycsColor.warning)
                }
                Button { Task { await appState.resume() } } label: {
                    Label("Resume now", systemImage: "play.fill")
                        .font(PrivycsFont.ui(14, .semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(PrivycsColor.teal)
            }
            .padding(12)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 12).fill(PrivycsColor.surface))
        } else if status.connected {
            Button { showPauseSheet = true } label: {
                Label("Pause", systemImage: "pause.circle")
                    .font(PrivycsFont.ui(14, .medium))
            }
            .buttonStyle(.bordered)
            .tint(.secondary)
        }
    }

    /// Countdown label for a timed pause; "Paused" for an indefinite one.
    private var pausedLabel: String {
        guard let until = appState.pausedUntil, until != .distantFuture else { return loc("Paused") }
        let secs = max(0, Int(until.timeIntervalSinceNow))
        if secs >= 3600 { return loc("Paused — resumes in \(secs / 3600)h \((secs % 3600) / 60)m") }
        if secs >= 60 { return loc("Paused — resumes in \(secs / 60)m \(secs % 60)s") }
        return loc("Paused — resumes in \(secs)s")
    }

    // MARK: Target picker (connections + pools)

    private var targetPicker: some View {
        Button {
            showPicker.toggle()
        } label: {
            HStack(spacing: 10) {
                if let p = appState.selectedPool {
                    Image(systemName: "circle.grid.3x3.fill").foregroundStyle(PrivycsColor.accent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(p.name).font(PrivycsFont.ui(15, .semibold))
                        Text("\(p.policy.displayName) · \(p.members.count) servers")
                            .font(PrivycsFont.ui(11)).foregroundStyle(.secondary)
                    }
                } else if let c = appState.selectedConnection {
                    Image(systemName: "shield.lefthalf.filled").foregroundStyle(PrivycsColor.accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(c.name).font(PrivycsFont.ui(15, .semibold))
                        // All protocols this connection holds (not just the
                        // active one) — small brand-tinted logos.
                        protocolLogos(for: c)
                    }
                } else {
                    Text("Select connection").font(PrivycsFont.ui(15))
                }
                Spacer()
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 12).fill(PrivycsColor.surface))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(PrivycsColor.outline.opacity(0.4), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .foregroundStyle(PrivycsColor.onSurface)
        // Always usable — even while connected. Picking a different target
        // switches live (disconnect old → connect new). Only blocked during
        // the brief connect transition.
        .disabled(appState.connecting)
        .popover(isPresented: $showPicker, arrowEdge: .top) {
            // presentationCompactAdaptation keeps it a popover on iPhone, but is
            // iOS 16.4+; on iOS 15 the popover adapts to a sheet (default).
            if #available(iOS 16.4, *) {
                pickerList
                    .frame(minWidth: 300, minHeight: 220)
                    .presentationCompactAdaptation(.popover)
            } else {
                pickerList
                    .frame(minWidth: 300, minHeight: 220)
            }
        }
    }

    private var pickerList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if !appState.connections.isEmpty {
                    pickerHeader(loc("Connections"))
                    ForEach(appState.connections) { c in
                        pickerRow(
                            title: c.name,
                            subtitle: distinctProtocols(c).map { $0.displayName }.joined(separator: " · "),
                            selected: appState.selectedTargetID == c.id
                                || (appState.selectedTargetID.isEmpty && appState.connections.first?.id == c.id),
                            accent: activeProto(c)?.brandColor ?? PrivycsColor.teal
                        ) {
                            showPicker = false
                            Task { await appState.selectTarget(c.id) }
                        }
                    }
                }
                if !appState.pools.isEmpty {
                    Divider().padding(.vertical, 4)
                    pickerHeader(loc("Pools"))
                    ForEach(appState.pools) { p in
                        pickerRow(
                            title: p.name,
                            subtitle: "\(p.policy.displayName) · \(p.members.count)",
                            selected: appState.selectedTargetID == "pool:\(p.id)"
                                || (appState.selectedTargetID.isEmpty
                                    && appState.connections.isEmpty
                                    && appState.pools.first?.id == p.id),
                            accent: PrivycsColor.teal
                        ) {
                            showPicker = false
                            Task { await appState.selectTarget("pool:\(p.id)") }
                        }
                    }
                }
            }
            .padding(.vertical, 8)
        }
    }

    private func pickerHeader(_ t: String) -> some View {
        Text(t.uppercased())
            .font(PrivycsFont.ui(11, .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.top, 6).padding(.bottom, 2)
    }

    private func pickerRow(title: String, subtitle: String, selected: Bool, accent: Color, tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            HStack(spacing: 10) {
                Circle()
                    .fill(selected ? accent : Color.clear)
                    .overlay(Circle().stroke(accent.opacity(0.5), lineWidth: 1))
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(PrivycsFont.ui(14, .medium))
                    if !subtitle.isEmpty {
                        Text(subtitle).font(PrivycsFont.ui(11)).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 16).padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(PrivycsColor.onSurface)
    }

    // MARK: Multi-config protocol badge row

    /// Protocol pills appear for any standard (non-pool) connection that holds
    /// at least one protocol — matching Android & Desktop, which both render the
    /// badge row even for a single-protocol connection (informational; tapping a
    /// multi-config protocol opens the picker). Previously iOS gated on `> 1`,
    /// so a connection with only WireGuard (e.g. 4 single-protocol WG configs)
    /// showed NO pill on iOS while Android/Desktop showed a WireGuard pill —
    /// the lone cross-platform inconsistency. Never shown for a pool (it has its
    /// own indicator card).
    private var showProtocolPills: Bool {
        appState.activePool == nil && appState.selectedPool == nil && !uniqueProtocols.isEmpty
    }

    private var protocolBadgeRow: some View {
        // Single line, swipe left/right — Android LazyRow parity. The protocol
        // names make the row wider than the screen with 3-4 protocols, so a
        // horizontal scroll keeps it one line instead of wrapping to two.
        #if os(macOS)
        // Swiping a row sideways is awkward with a mouse, so wrap instead.
        FlowRow(spacing: 6) { protocolBadges }
        #else
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) { protocolBadges }
                .padding(.horizontal, 2)
        }
        #endif
    }

    private var protocolBadges: some View {
        ForEach(uniqueProtocols, id: \.self) { p in
            // ×N count of same-protocol configs — Connect screen only.
            // Only the protocol that would actually start (or is live)
            // is brand-coloured; the rest render grey (Android parity).
            Button {
                // Android parity (ConnectScreen.kt): a protocol with a
                // SINGLE config switches straight away; only a group of
                // several opens the picker — and then filtered to that
                // protocol instead of listing every config.
                let group = configs(for: p)
                if group.count > 1 {
                    pickerProtocol = p
                    showConfigSheet = true
                } else if let cfg = group.first,
                          let conn = appState.selectedConnection,
                          cfg.id != conn.activeConfigID {
                    Task { await appState.setActiveConfig(connectionID: conn.id, configID: cfg.id) }
                }
            } label: {
                ProtocolBadge(proto: p,
                              active: p == appState.displayProtocol,
                              showName: true,
                              count: configCount(p))
            }
            .buttonStyle(.plain)
            .disabled(autoProtocolSelection || appState.connecting)
            .opacity(autoProtocolSelection ? 0.5 : 1.0)
        }
    }

    private var uniqueProtocols: [VpnProtocol] {
        guard let c = appState.selectedConnection else { return [] }
        var seen = Set<VpnProtocol>()
        return c.protocols.compactMap { seen.insert($0.protocol).inserted ? $0.protocol : nil }
    }

    /// The selected connection's configs for one protocol, in stored order.
    private func configs(for p: VpnProtocol) -> [ProtocolConfig] {
        appState.selectedConnection?.protocols.filter { $0.protocol == p } ?? []
    }

    /// Number of same-protocol configs in the selected connection.
    private func configCount(_ p: VpnProtocol) -> Int {
        let n = configs(for: p).count
        return n == 0 ? 1 : n
    }

    /// Resolved ISO country for the active single-connection endpoint (""
    /// for pools or until resolved by the background IP→country lookup).
    private var singleConnectionCC: String {
        guard appState.activePool == nil, let c = appState.selectedConnection,
              let cfg = c.protocols.first(where: { $0.id == c.activeConfigID }) ?? c.protocols.first
        else { return "" }
        return appState.endpointCountries[PoolImporter.endpointHost(cfg.serverAddress)] ?? ""
    }

    /// Distinct protocols a connection holds, in first-seen order.
    private func distinctProtocols(_ c: SavedConnection) -> [VpnProtocol] {
        var seen = Set<VpnProtocol>()
        var out: [VpnProtocol] = []
        for cfg in c.protocols where seen.insert(cfg.protocol).inserted { out.append(cfg.protocol) }
        return out
    }

    /// Row of small brand-tinted logos for every protocol in a connection.
    private func protocolLogos(for c: SavedConnection) -> some View {
        HStack(spacing: 5) {
            ForEach(distinctProtocols(c), id: \.self) { p in
                Image(p.assetName)
                    .renderingMode(.template)
                    .resizable().scaledToFit()
                    .frame(width: 13, height: 13)
                    .foregroundStyle(p.brandColor)
            }
        }
    }

    // MARK: Stats

    // Flag + city, country line (Android parity). Pool path uses the
    // broadcast member country/name; single-connection path falls back to
    // the server country code + connection name (often "<cc>-<city3>-…").
    @ViewBuilder private var locationLine: some View {
        let poolCC = status.activeMemberCountry.isEmpty ? status.serverCountryCode : status.activeMemberCountry
        // Single connection: fall back to the resolved endpoint country (IP→DB).
        let cc = poolCC.isEmpty ? singleConnectionCC : poolCC
        let labelName = status.activeMemberName.isEmpty ? status.connectionName : status.activeMemberName
        let flag = PoolHostnameLabels.flagEmoji(cc)
        let city = PoolHostnameLabels.cityFromHostname(labelName)
        let country = PoolHostnameLabels.countryNameFromCode(cc, locale: locale)
        // Endpoint host/IP (port stripped) — appended after the country so
        // the line reads e.g. "🇩🇪  Deutschland · zerotrust.privycs.com".
        let host = PoolImporter.endpointHost(formatEndpoint(status.serverEndpoint))
        let loc: String = {
            var parts: [String] = []
            if !city.isEmpty && !country.isEmpty { parts.append("\(city), \(country)") }
            else if !city.isEmpty { parts.append(city) }
            else if !country.isEmpty { parts.append(country) }
            if !host.isEmpty { parts.append(host) }
            let joined = parts.joined(separator: " · ")
            guard !joined.isEmpty else { return "" }
            return flag.isEmpty ? joined : flag + "  " + joined
        }()
        if !loc.isEmpty {
            Text(loc).font(PrivycsFont.ui(13)).foregroundStyle(.secondary)
        }
    }

    private var statsRow: some View {
        HStack(spacing: 12) {
            TransferStatsCard(
                title: loc("Download"), icon: "arrow.down",
                totalBytes: status.rxBytes, speedBytesPerSec: appState.rxSpeed,
                history: appState.rxHistory, tint: Color(hex: 0x22C55E)   // green-500 (Android parity)
            )
            TransferStatsCard(
                title: loc("Upload"), icon: "arrow.up",
                totalBytes: status.txBytes, speedBytesPerSec: appState.txSpeed,
                history: appState.txHistory, tint: Color(hex: 0x3B82F6)   // blue-500 (Android parity)
            )
        }
    }

    // Detail panel — analog Android ConnectionDetails: exactly VPN IP /
    // Endpoint / Last handshake, each conditional on a non-blank value,
    // monospace, comma-separated values split onto separate lines.
    // (Dropped the iOS-only "Protocol" + "Uptime" rows — Protocol is
    // already shown by the badges, uptime now has its own line.)
    private var connectionDetails: some View {
        VStack(spacing: 0) {
            if !status.localAddress.isEmpty {
                detailRow(loc("VPN IP"), value: status.localAddress)
            }
            if !status.serverEndpoint.isEmpty {
                detailRow(loc("Endpoint"), value: formatEndpoint(status.serverEndpoint))
            }
            if !status.lastHandshake.isEmpty {
                detailRow(loc("Last handshake"), value: status.lastHandshake)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 12).fill(PrivycsColor.surface))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(PrivycsColor.outline.opacity(0.4), lineWidth: 0.5))
    }

    private func detailRow(_ label: String, value: String) -> some View {
        // Split comma-separated values (e.g. "10.0.0.2/32, fd00::2/128")
        // onto separate right-aligned lines — Android DetailRow behavior.
        let parts = value.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return HStack(alignment: .top) {
            Text(label).font(PrivycsFont.ui(13)).foregroundStyle(.secondary)
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                ForEach(parts, id: \.self) { part in
                    Text(part).font(PrivycsFont.mono(13))
                        .foregroundStyle(PrivycsColor.onSurface)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func errorCard(_ msg: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(PrivycsColor.error)
            Text(msg).font(PrivycsFont.ui(13)).foregroundStyle(PrivycsColor.onSurface)
            Spacer()
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(PrivycsColor.error.opacity(0.12)))
    }

    private var welcomeView: some View {
        VStack(spacing: 16) {
            Image("ic_privycs_logo")
                .resizable()
                .scaledToFit()
                .frame(width: 96, height: 96)
            Text("Welcome to Privycs VPN")
                .font(PrivycsFont.ui(20, .semibold))
                .foregroundStyle(PrivycsColor.onSurface)
            Text("Import a configuration to get started.")
                .font(PrivycsFont.ui(14)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.top, 80)
    }

    // MARK: helpers

    private func activeProto(_ c: SavedConnection) -> VpnProtocol? {
        if let cfg = c.protocols.first(where: { $0.id == c.activeConfigID }) {
            return cfg.protocol
        }
        return c.protocols.first?.protocol
    }

    /// Defensive: normalize a stray "Endpoint(host: X port: Y)" struct
    /// description into "X:Y". Bridges now emit host:port directly, but a
    /// value cached before this fix would still be the struct form.
    private func formatEndpoint(_ s: String) -> String {
        guard s.hasPrefix("Endpoint(") else { return s }
        func field(_ key: String) -> String {
            guard let r = s.range(of: "\(key): ") else { return "" }
            return String(s[r.upperBound...].prefix(while: { $0 != "," && $0 != " " && $0 != ")" }))
        }
        let host = field("host"), port = field("port")
        return (!host.isEmpty && !port.isEmpty) ? "\(host):\(port)" : s
    }

    private func formatUptime(_ secs: Int64) -> String {
        let h = secs / 3600, m = (secs % 3600) / 60, s = secs % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s)
                     : String(format: "%02d:%02d", m, s)
    }
}

/// Bottom-sheet to pick the active ProtocolConfig when a connection
/// holds more than one (multi-config-per-protocol). Port of Android's
/// MultiConfigPickerSheet.
struct MultiConfigPickerSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    /// When set, only this protocol's configs are listed (the pill the user
    /// tapped). nil keeps the full list for any other caller.
    var filterProtocol: VpnProtocol? = nil

    private func configs(of c: SavedConnection) -> [ProtocolConfig] {
        guard let p = filterProtocol else { return c.protocols }
        return c.protocols.filter { $0.protocol == p }
    }

    var body: some View {
        AdaptiveNavStack {
            CardList {
                if let c = appState.selectedConnection {
                    ForEach(configs(of: c)) { cfg in
                        HStack(spacing: 10) {
                            ProtocolBadge(proto: cfg.protocol)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(cfg.nickname.isEmpty ? cfg.filename : cfg.nickname)
                                    .font(PrivycsFont.ui(14, .medium))
                                if !cfg.serverAddress.isEmpty {
                                    Text(cfg.serverAddress).font(PrivycsFont.ui(11))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if cfg.id == c.activeConfigID {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(PrivycsColor.accent)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            Task { await selectConfig(cfg, in: c) }
                        }
                    }
                }
            }
            .navigationTitle(loc("Choose protocol"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .pvcsClose) {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
    }

    private func selectConfig(_ cfg: ProtocolConfig, in c: SavedConnection) async {
        // Route through setActiveConfig so that picking a protocol on the
        // CONNECTED connection reconnects live with it (Android parity) —
        // not just persists the flag.
        await appState.setActiveConfig(connectionID: c.id, configID: cfg.id)
        dismiss()
    }
}
