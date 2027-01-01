import SwiftUI
import UniformTypeIdentifiers
import PrivycsCore

/// Configs screen — port of Android ConnectionsScreen. Per-connection
/// protocol badges (tap to switch active config), "+" to add another
/// protocol/config to a connection, rename, delete-config, delete-
/// connection; pools navigate to PoolDetailView.
struct ConnectionsView: View {
    @EnvironmentObject private var appState: AppState
    @State private var addProtocolFor: SavedConnection?
    @State private var editConnFor: SavedConnection?
    @State private var editConfigFor: EditConfigTarget?
    @State private var confirmDelete: SavedConnection?

    /// Identifiable wrapper so a (connection, config) pair can drive a
    /// `.sheet(item:)` for the raw-config editor.
    struct EditConfigTarget: Identifiable {
        let connectionID: String
        let config: ProtocolConfig
        var id: String { config.id }
    }

    var body: some View {
        AdaptiveNavStack {
            CardList {
                if !appState.pools.isEmpty {
                    Section("Pools") {
                        ForEach(appState.pools) { pool in
                            NavigationLink {
                                PoolDetailView(pool: pool).environmentObject(appState)
                            } label: { poolRow(pool) }
                            .pvcsDeleteMenu {
                                if let i = appState.pools.firstIndex(where: { $0.id == pool.id }) {
                                    deletePools(at: IndexSet(integer: i))
                                }
                            }
                        }
                        .onDelete(perform: deletePools)
                    }
                }
                Section("Connections") {
                    if appState.connections.isEmpty {
                        Text("No configs yet. Use the Add tab to import.")
                            .foregroundStyle(.secondary).font(PrivycsFont.callout)
                    } else {
                        ForEach(appState.connections) { conn in
                            connectionRow(conn)
                                .pvcsDeleteMenu { confirmDelete = conn }
                        }
                        .onDelete(perform: deleteConnections)
                    }
                }
            }
            .navigationTitle(loc("Configs"))
            .confirmationDialog(confirmDelete?.name ?? "", isPresented: Binding(
                get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }
            ), presenting: confirmDelete) { conn in
                Button("Delete", role: .destructive) { delete(conn) }
            }
            .sheet(item: $addProtocolFor) { conn in
                AddProtocolSheet(connection: conn).environmentObject(appState)
            }
            .sheet(item: $editConnFor) { conn in
                EditConnectionSheet(connection: conn).environmentObject(appState)
            }
            .sheet(item: $editConfigFor) { target in
                EditProtocolConfigSheet(connectionID: target.connectionID, config: target.config)
                    .environmentObject(appState)
            }
        }
    }

    private func poolRow(_ pool: Pool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "circle.grid.3x3.fill").foregroundStyle(PrivycsColor.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(pool.name).font(PrivycsFont.body)
                Text("\(pool.policy.displayName) · \(pool.members.count) servers")
                    .font(PrivycsFont.caption2).foregroundStyle(.secondary)
            }
            if appState.activePool?.id == pool.id {
                Spacer()
                Text("Active").font(PrivycsFont.caption2.weight(.semibold)).foregroundStyle(PrivycsColor.accent)
            }
        }
    }

    private func connectionRow(_ conn: SavedConnection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(conn.name).font(PrivycsFont.body)
                if !conn.dnsOverride.isEmpty {
                    Image(systemName: "lock.shield").font(PrivycsFont.caption2).foregroundStyle(PrivycsColor.accent)
                }
                Spacer()
                Button { editConnFor = conn } label: {
                    Image(systemName: "pencil").font(PrivycsFont.caption)
                }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                #if os(macOS)
                Button(role: .destructive) { confirmDelete = conn } label: {
                    Image(systemName: "trash").font(PrivycsFont.caption)
                }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .accessibilityLabel(Text("Delete"))
                #endif
            }
            // ONE badge PER CONFIG (Android ConnectionsScreen parity) —
            // protocol logo + server endpoint host, so a connection holding
            // e.g. two WG entries shows both with their servers. Tap switches
            // the active config (reconnects if this connection is live). The
            // ×N grouped count lives only on the Connect screen.
            AdaptiveFlow(spacing: 6) {
                ForEach(conn.protocols) { cfg in
                    // Badge + an explicit delete (×) button, grouped so they
                    // wrap together. The badge taps to switch the active
                    // config; the × removes that config (shown only when the
                    // connection has more than one — never delete the last).
                    HStack(spacing: 3) {
                        Button {
                            Task { await appState.setActiveConfig(connectionID: conn.id, configID: cfg.id) }
                        } label: {
                            ProtocolBadge(
                                proto: cfg.protocol,
                                endpoint: endpointLabel(cfg),
                                active: cfg.id == conn.activeConfigID,
                                count: 1
                            )
                        }
                        // .borderless (not .plain) so each control is an
                        // independent tap target inside the List row.
                        .buttonStyle(.borderless)
                        .contextMenu {
                            if cfg.protocol == .wireguard || cfg.protocol == .amneziawg || cfg.protocol == .openvpn {
                                Button {
                                    editConfigFor = EditConfigTarget(connectionID: conn.id, config: cfg)
                                } label: { Label("Edit \(configLabel(cfg))", systemImage: "pencil") }
                            }
                            if cfg.wantsLogin {
                                Button {
                                    appState.editLogin(connectionID: conn.id, configID: cfg.id)
                                } label: { Label("Change user name and password", systemImage: "key") }
                            }
                        }
                        if conn.protocols.count > 1 {
                            Button(role: .destructive) {
                                Task { await appState.removeConfig(connectionID: conn.id, configID: cfg.id) }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 14))
                                    .foregroundStyle(PrivycsColor.error.opacity(0.85))
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                Button { addProtocolFor = conn } label: {
                    Image(systemName: "plus.circle").font(.system(size: 16)).foregroundStyle(PrivycsColor.accent)
                }
                .buttonStyle(.borderless)
            }
            // Per-protocol VPN-IP summary (Android parity) — only configs
            // that have a cached inner address from a prior connect.
            let withIP = conn.protocols.filter { !$0.localAddress.isEmpty }
            if !withIP.isEmpty {
                Text(withIP.map { "\($0.protocol.shortLabel): \($0.localAddress)" }.joined(separator: " · "))
                    .font(PrivycsFont.caption2Mono).foregroundStyle(.secondary)
                    #if os(macOS)
                    .fixedSize(horizontal: false, vertical: true)
                    #else
                    .lineLimit(1).truncationMode(.middle)
                    #endif
            }
        }
        .padding(.vertical, 2)
    }

    /// Human label for a config in context menus (nickname → filename → proto).
    private func configLabel(_ cfg: ProtocolConfig) -> String {
        if !cfg.nickname.isEmpty { return cfg.nickname }
        if !cfg.filename.isEmpty { return cfg.filename }
        return cfg.protocol.shortLabel
    }

    /// Endpoint label for a config badge: just the host (port stripped). No
    /// country flag on the Configs screen — flags aren't needed here and the
    /// shorter label lets badges sit two-up.
    private func endpointLabel(_ cfg: ProtocolConfig) -> String {
        endpointHost(cfg.serverAddress)
    }

    /// Strip the port for a compact endpoint display in the badge.
    private func endpointHost(_ s: String) -> String {
        guard !s.isEmpty else { return s }
        if s.hasPrefix("["), let close = s.firstIndex(of: "]") {   // [IPv6]:port
            return String(s[s.index(after: s.startIndex)..<close])
        }
        return s.split(separator: ":").first.map(String.init) ?? s
    }

    private func delete(_ conn: SavedConnection) {
        if let i = appState.connections.firstIndex(where: { $0.id == conn.id }) {
            deleteConnections(at: IndexSet(integer: i))
        }
    }

    private func deleteConnections(at offsets: IndexSet) {
        // Capture name+id BEFORE delete: the OS VPN config (NETunnelProviderManager
        // / NEVPNManager) is matched by the connection name and must be removed
        // too, else it orphans in iOS Settings ▸ VPN after an in-app delete.
        let targets = offsets.map { (id: appState.connections[$0].id, name: appState.connections[$0].name) }
        let deletedIDs = Set(targets.map { $0.id })
        // Connections that will SURVIVE this delete and still use IPSec. The
        // IKEv2 personal-VPN slot is shared by every IPSec connection (matched
        // only by name), so it must not be torn down while another IPSec
        // connection still needs it.
        let otherIPSecRemain = appState.connections.contains { c in
            !deletedIDs.contains(c.id) && c.protocols.contains { $0.protocol == .ipsec }
        }
        Task {
            for t in targets {
                try? await appState.connectionRepo.delete(t.id)
                await appState.tunnelManager.removeOSConfigs(connectionName: t.name, otherIPSecConnectionsRemain: otherIPSecRemain)
            }
            appState.connections = (try? await appState.connectionRepo.loadAll()) ?? []
            // If the deleted connection was selected, repick + refresh the widget
            // so it stops showing the now-gone connection.
            if targets.contains(where: { $0.id == appState.selectedTargetID }) {
                appState.selectedTargetID = appState.connections.first?.id ?? ""
            }
            appState.pushWidgetSnapshot()
        }
    }

    private func deletePools(at offsets: IndexSet) {
        let targets = offsets.map { (id: appState.pools[$0].id, name: appState.pools[$0].name) }
        Task {
            for t in targets {
                try? await appState.poolRepo.delete(t.id)
                // Pool connects run under a synth connection named after the pool,
                // so its OS VPN config is keyed by the pool name — remove it too.
                await appState.tunnelManager.removeOSConfigs(connectionName: t.name)
                if appState.activePool?.id == t.id {
                    appState.activePool = nil
                    appState.activePoolMember = nil
                    appState.selectedTargetID = ""
                }
            }
            appState.pools = (try? await appState.poolRepo.loadAll()) ?? []
            appState.pushWidgetSnapshot()
        }
    }
}

/// Sheet to add another protocol/config to an EXISTING connection —
/// file import or gateway pull, both targeting `connection.id`.
struct AddProtocolSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let connection: SavedConnection

    @State private var showFileImporter = false
    @State private var showGateway = false
    @State private var note: String?

    var body: some View {
        AdaptiveNavStack {
            CardList {
                Section {
                    Button {
                        showFileImporter = true
                    } label: { Label("Import from file", systemImage: "doc.badge.plus") }
                    Button {
                        showGateway = true
                    } label: { Label("Pull from Privycs Gateway", systemImage: "cloud.bolt") }
                        .disabled(appState.gatewayClient == nil)
                } footer: {
                    Text("Adds another protocol to “\(connection.name)”.")
                }
                if let note { Section { Label(note, systemImage: "checkmark.circle.fill").foregroundStyle(PrivycsColor.connected) } }
            }
            .navigationTitle(loc("Add Protocol"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .pvcsClose) { Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) } }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [UTType.data], allowsMultipleSelection: false) { result in
                Task { await handleFile(result) }
            }
            .sheet(isPresented: $showGateway) {
                GatewayConfigSheet(targetConnectionID: connection.id).environmentObject(appState)
            }
        }
    }

    private func handleFile(_ result: Result<[URL], Error>) async {
        guard case .success(let urls) = result, let url = urls.first else { return }
        guard url.startAccessingSecurityScopedResource() else { return }
        defer { url.stopAccessingSecurityScopedResource() }
        guard let data = try? Data(contentsOf: url), let raw = String(data: data, encoding: .utf8) else {
            note = loc("Could not read file"); return
        }
        await appState.importConnection(
            name: connection.name,
            filename: url.lastPathComponent,
            content: raw,
            intoConnectionID: connection.id
        )
        note = loc("Added \(url.lastPathComponent)")
        try? await Task.sleep(nanoseconds: UInt64(0.8 * 1_000_000_000))
        dismiss()
    }
}

/// Wrapping pill row: the iOS 16 `Layout`-based FlowRow when available, else a
/// plain HStack on iOS 15 (a connection has ≤4 protocol badges, which fit a row
/// on the iPads that run iOS 15).
struct AdaptiveFlow<Content: View>: View {
    var spacing: CGFloat = 6
    @ViewBuilder let content: () -> Content
    var body: some View {
        if #available(iOS 16, *) {
            FlowRow(spacing: spacing) { content() }
        } else {
            HStack(spacing: spacing) { content() }
        }
    }
}

/// Minimal wrapping HStack (SwiftUI has no native FlowLayout pre-iOS16
/// Layout; this is a simple wrap using the iOS 16 Layout protocol).
@available(iOS 16, *)
struct FlowRow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for sv in subviews {
            let s = sv.sizeThatFits(.unspecified)
            if x + s.width > maxWidth { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += s.width + spacing
            rowHeight = max(rowHeight, s.height)
        }
        return CGSize(width: maxWidth == .infinity ? x : maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x: CGFloat = bounds.minX, y: CGFloat = bounds.minY, rowHeight: CGFloat = 0
        for sv in subviews {
            let s = sv.sizeThatFits(.unspecified)
            if x - bounds.minX + s.width > maxWidth { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            sv.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            rowHeight = max(rowHeight, s.height)
        }
    }
}

/// Edit a connection's name + per-connection DNS override (Android's
/// edit-connection dialog had both; iOS previously only renamed).
struct EditConnectionSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let connection: SavedConnection
    @State private var name: String
    @State private var dns: String
    /// Per-protocol MTU override draft. An empty map means inherit,
    /// which is what the connect path reads an absent value as.
    @State private var mtu: [String: Int]

    init(connection: SavedConnection) {
        self.connection = connection
        _name = State(initialValue: connection.name)
        _dns = State(initialValue: connection.dnsOverride)
        _mtu = State(initialValue: connection.mtuOverride)
    }

    var body: some View {
        AdaptiveNavStack {
            Form {
                Section("Name") {
                    TextField("Name", text: $name, prompt: pvcsPrompt(Text("Name")))
                        .pvcsPlaceholder(Text("Name"), when: name.isEmpty)
                }
                Section {
                    DnsField(value: $dns)
                } header: {
                    Text("DNS override")
                } footer: {
                    Text("Comma-separated DNS servers used while this connection is active. Empty = use the global setting.")
                }
                Section {
                    MtuField(
                        value: $mtu,
                        showProbe: true,
                        connected: appState.status.connected,
                        activeProtocol: appState.status.activeProtocol
                    )
                } header: {
                    Text("MTU Override")
                } footer: {
                    Text("Per-protocol MTU for this connection. Empty inherits the global value.")
                }
            }
            .navigationTitle(loc("Edit connection"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .pvcsTrailing) { Button("Save") { Task { await save() } } }
                ToolbarItem(placement: .pvcsLeading) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            }
        }
    }

    private func save() async {
        var updated = connection
        let n = name.trimmingCharacters(in: .whitespaces)
        if !n.isEmpty { updated.name = n }
        updated.dnsOverride = dns.trimmingCharacters(in: .whitespaces)
        updated.mtuOverride = MtuOverride.normalize(mtu)
        try? await appState.connectionRepo.save(updated)
        appState.connections = (try? await appState.connectionRepo.loadAll()) ?? appState.connections
        dismiss()
    }
}

/// Raw config text editor for a WireGuard/AmneziaWG/OpenVPN config —
/// re-parses + validates on save (port of Android's edit-protocol dialog).
struct EditProtocolConfigSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let connectionID: String
    let config: ProtocolConfig
    @State private var text: String
    @State private var error: String?

    init(connectionID: String, config: ProtocolConfig) {
        self.connectionID = connectionID
        self.config = config
        // Saved credentials have their own dialog; saving puts them back.
        _text = State(initialValue: config.protocol == .openvpn
            ? OvpnCredentials.split(config.configContent).bare : config.configContent)
    }

    var body: some View {
        AdaptiveNavStack {
            VStack(spacing: 0) {
                TextEditor(text: $text)
                    .font(PrivycsFont.mono(12))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .padding(8)
                if let error {
                    Text(error).font(PrivycsFont.caption).foregroundStyle(PrivycsColor.error)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
                }
            }
            .navigationTitle(loc("Edit \(config.protocol.shortLabel)"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .pvcsTrailing) { Button("Save") { Task { await save() } } }
                ToolbarItem(placement: .pvcsLeading) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            }
        }
    }

    private func save() async {
        let detected = ConfigImport.detectProtocol(filename: config.filename, content: text)
        guard detected == config.protocol else {
            error = loc("This no longer parses as \(config.protocol.shortLabel).")
            return
        }
        let updated = ProtocolConfig(
            id: config.id, protocol: config.protocol, filename: config.filename,
            nickname: config.nickname, configContent: text,
            serverAddress: ConfigImport.extractServerAddress(text, config.protocol),
            localAddress: config.localAddress, addedAt: config.addedAt
        )
        _ = try? await appState.connectionRepo.addOrUpdate(connectionID: connectionID, name: "", config: updated)
        appState.connections = (try? await appState.connectionRepo.loadAll()) ?? appState.connections
        dismiss()
    }
}
