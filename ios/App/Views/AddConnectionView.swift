import SwiftUI
import UniformTypeIdentifiers
import PrivycsCore

/// Add screen — file import (.conf/.ovpn/.sswan/.mobileconfig),
/// QR scan (raw WireGuard config or privycs:// enrollment), and
/// gateway config pull. Port of Android's AddConnectionScreen.
struct AddConnectionView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showFileImporter = false
    @State private var showQRScanner = false
    @State private var showGatewaySheet = false
    @State private var showAddPool = false
    @State private var importErrorMessage: String?
    @State private var importedNote: String?
    // Pool import: the tab-root .fileImporter is reused for pools (it presents
    // reliably here and has no parent sheet to mis-dismiss on iOS 15). When this
    // flag is set, a successful import hands the files to AddPoolView instead of
    // importing them as single connections. [v1.1.4]
    @State private var importingForPool = false
    @State private var pickedPoolConfigs: [PoolImporter.ExtractedConfig] = []

    var body: some View {
        AdaptiveNavStack {
            CardList {
                Section {
                    Button {
                        importingForPool = false   // guard against a stale pool flag from a cancelled pick
                        showFileImporter = true
                    } label: {
                        Label("Import from file", systemImage: "doc.badge.plus")
                    }
                    .pvcsRowButton()
                    Button {
                        showQRScanner = true
                    } label: {
                        Label("Scan QR code", systemImage: "qrcode.viewfinder")
                    }
                    .pvcsRowButton()
                    Button {
                        showGatewaySheet = true
                    } label: {
                        Label("Pull from Privycs Gateway", systemImage: "cloud.bolt")
                    }
                    .pvcsRowButton()
                    .disabled(appState.gatewayClient == nil)
                } header: {
                    Text("Single connection")
                } footer: {
                    Text(appState.gatewayClient == nil
                         ? "Supported: .conf (WireGuard/AmneziaWG), .ovpn (OpenVPN), .sswan / .mobileconfig (IPSec). Configure a gateway in Settings to pull remote configs."
                         : "Supported: .conf, .ovpn, .sswan / .mobileconfig. Or pull your configs from the gateway.")
                }
                Section {
                    Button {
                        // Pick the pool files at the tab root FIRST (the
                        // .fileImporter presents reliably here and has no parent
                        // sheet to mis-dismiss), THEN open the pool-config sheet
                        // with the chosen files. Sidesteps the iOS-15 nested-
                        // importer bug entirely. [v1.1.4]
                        importingForPool = true
                        pickedPoolConfigs = []
                        showFileImporter = true
                    } label: {
                        Label("Create a VPN pool", systemImage: "circle.grid.3x3.fill")
                    }
                    .pvcsRowButton()
                } header: {
                    Text("VPN pool")
                } footer: {
                    Text("Bundle several servers into a pool and let the app rotate between them (geo-nearest / round-robin / random) with automatic failover. Import individual configs or a single .zip archive.")
                }
                if let note = importedNote {
                    Section { Label(note, systemImage: "checkmark.circle.fill").foregroundStyle(PrivycsColor.connected) }
                }
                if let err = importErrorMessage {
                    Section { Text(err).foregroundStyle(.red).font(PrivycsFont.caption) }
                }
            }
            .navigationTitle(loc("Add Config"))
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [UTType.data],
                allowsMultipleSelection: true
            ) { result in
                Task { await handleImport(result) }
            }
            .sheet(isPresented: $showQRScanner) {
                QRScannerView { raw in
                    showQRScanner = false
                    Task { await handleQRScan(raw) }
                }
            }
            .sheet(isPresented: $showGatewaySheet) {
                GatewayConfigSheet().environmentObject(appState)
            }
            .sheet(isPresented: $showAddPool) {
                AddPoolView(initialConfigs: pickedPoolConfigs).environmentObject(appState)
            }
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) async {
        // Pool-import branch: hand the chosen files to AddPoolView instead of
        // importing them as single connections. [v1.1.4]
        if importingForPool {
            importingForPool = false
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            // Read + extract the configs NOW, inside the file-importer security
            // scope. Deferring the read to AddPoolView's Save was unreliable (the
            // security-scoped grant can lapse → 0 configs → Save stayed disabled),
            // so we hand AddPoolView already-read content instead of URLs. [v1.1.3.3]
            var collected: [PoolImporter.ExtractedConfig] = []
            for url in urls {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url) else {
                    PrivycsLog.log("Pool import: could not read \(url.lastPathComponent)")
                    continue
                }
                // Magic-byte ZIP detection (the importer may strip the .zip
                // extension) + dependency-free reader; or a single loose config.
                let extracted = PoolImporter.extractConfigs(fromFileData: data, filename: url.lastPathComponent)
                PrivycsLog.log("Pool import: \(url.lastPathComponent) (\(data.count) B) → \(extracted.count) config(s)")
                collected += extracted
            }
            pickedPoolConfigs = collected
            if collected.isEmpty {
                importErrorMessage = loc("No valid config files found in the selection.")
            } else {
                showAddPool = true
            }
            return
        }
        importErrorMessage = nil; importedNote = nil
        guard case .success(let urls) = result else {
            if case .failure(let err) = result { importErrorMessage = err.localizedDescription }
            return
        }
        var count = 0
        for url in urls {
            guard url.startAccessingSecurityScopedResource() else { continue }
            defer { url.stopAccessingSecurityScopedResource() }
            // Read via Data → String to avoid the deprecated
            // String(contentsOf:encoding:) overload.
            guard let data = try? Data(contentsOf: url),
                  let raw = String(data: data, encoding: .utf8) else {
                importErrorMessage = loc("Could not read \(url.lastPathComponent)")
                continue
            }
            await appState.importConnection(
                name: ConfigImport.deriveConnectionName(url.lastPathComponent),
                filename: url.lastPathComponent,
                content: raw
            )
            count += 1
        }
        if count > 0 { importedNote = loc("\(count) config(s) imported") }
    }

    private func handleQRScan(_ raw: String) async {
        importErrorMessage = nil; importedNote = nil
        guard let payload = QRPayload.parse(raw) else {
            importErrorMessage = loc("Unrecognized QR code")
            return
        }
        switch payload {
        case .wireguard(let text), .amneziawg(let text), .openvpn(let text):
            await appState.importConnection(name: loc("Scanned config"), filename: "qr.conf", content: text)
            importedNote = loc("Imported from QR")
        case .privycsEnrollment(let url, let apiKey):
            await appState.applyGatewayEnrollment(url: url, apiKey: apiKey)
            importedNote = loc("Gateway enrolled — pull your configs")
            showGatewaySheet = true
        }
    }
}

/// Sheet listing the user's gateway configs (Pro "pull from gateway").
/// Fetches /api/v1/connect/my-configs, downloads + imports on tap.
struct GatewayConfigSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    /// When set, imported configs are added to this existing connection
    /// (add-protocol flow); nil = each import becomes a new connection.
    var targetConnectionID: String? = nil

    @State private var entries: [RemoteConfigEntry] = []
    @State private var loading = true
    @State private var error: String?
    /// Identity of the row currently importing — the composite `entry.id`, not the
    /// gateway's number, which repeats across protocols and would spin two rows.
    @State private var importingID: String?
    /// Identities of the rows already imported in this sheet — keyed by the
    /// composite `entry.id`, NOT the peer name. The same peer routinely exists as a
    /// WireGuard, an OpenVPN and an IPSec config under one name, so a name match put
    /// the "imported" checkmark on all three after importing one.
    @State private var importedIDs: Set<String> = []
    @State private var query = ""
    @State private var importTask: Task<Void, Never>?

    /// A Pro account can carry well over a hundred gateway configs. Match on BOTH
    /// the peer name and the interface name: peer names are often near-identical
    /// ("laptop", "laptop-2") and the interface name is what actually tells them
    /// apart.
    private var shownEntries: [RemoteConfigEntry] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return entries }
        return entries.filter {
            $0.name.localizedCaseInsensitiveContains(q) ||
                $0.interfaceName.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        AdaptiveNavStack {
            content
            .navigationTitle(loc("Remote Configs"))
            .navigationBarTitleDisplayMode(.inline)
            .task { await load() }
        }
    }

    /// On the Mac the search field and the cancel button are part of the sheet:
    /// with both in the window toolbar, the sheet had no visible way out.
    @ViewBuilder private var content: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TextField("Search by name or interface", text: $query,
                          prompt: pvcsPrompt(Text("Search by name or interface")))
                    .pvcsPlaceholder(Text("Search by name or interface"), when: query.isEmpty)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8).fill(PrivycsColor.surface))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(PrivycsColor.outline, lineWidth: 1))
                Button("Cancel") { cancel() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20).padding(.top, 14)
            list
        }
        // Escape while the search field has the focus.
        .onExitCommand { cancel() }
        #else
        list
            .searchable(text: $query, prompt: Text("Search by name or interface"))
            .toolbar {
                ToolbarItem(placement: .pvcsLeading) { Button("Cancel") { cancel() } }
            }
        #endif
    }

    private func cancel() {
        importTask?.cancel()
        dismiss()
    }

    private var list: some View {
        CardList {
            if loading {
                HStack { Spacer(); ProgressView(); Spacer() }
            } else if let error {
                Text(error).foregroundStyle(.red).font(PrivycsFont.callout)
            } else if entries.isEmpty {
                Text("No remote configs found.").foregroundStyle(.secondary)
            } else if shownEntries.isEmpty {
                Text("No configs match your search.").foregroundStyle(.secondary)
            } else {
                ForEach(shownEntries) { entry in
                    Button {
                        importTask = Task { await importEntry(entry) }
                    } label: {
                        HStack(spacing: 10) {
                            ProtocolBadge(proto: entry.protocol)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(entry.name).font(PrivycsFont.ui(14, .medium))
                                    .foregroundStyle(PrivycsColor.onSurface)
                                // Interface + assigned VPN IP (Android parity).
                                let detail = [entry.interfaceName, entry.vpnIP]
                                    .filter { !$0.isEmpty }.joined(separator: " · ")
                                if !detail.isEmpty {
                                    Text(detail).font(PrivycsFont.ui(11))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if importingID == entry.id {
                                ProgressView()
                            } else if importedIDs.contains(entry.id) {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(PrivycsColor.connected)
                            } else {
                                Image(systemName: "arrow.down.circle").foregroundStyle(PrivycsColor.accent)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            if !importedIDs.isEmpty {
                Section {
                    Label("Imported \(importedIDs.count) config(s) — closing…",
                          systemImage: "checkmark.circle.fill")
                        .foregroundStyle(PrivycsColor.connected)
                }
            }
        }
    }

    private func load() async {
        loading = true; error = nil
        defer { loading = false }
        guard let client = appState.gatewayClient else {
            error = loc("Gateway not configured. Set it in Settings.")
            return
        }
        do { entries = try await client.listMyConfigs() }
        catch { self.error = error.localizedDescription }
    }

    private func importEntry(_ entry: RemoteConfigEntry) async {
        guard let client = appState.gatewayClient else { return }
        importingID = entry.id
        defer { importingID = nil }
        do {
            let raw = try await client.fetchConfig(entry: entry)
            try Task.checkCancellation()
            let ext: String
            switch entry.protocol {
            case .openvpn: ext = "ovpn"
            case .ipsec: ext = "sswan"
            default: ext = "conf"
            }
            // Stable, gateway-indexed id like Android ("gw-<proto>-<id>") so a
            // re-download matches+updates in place instead of duplicating, and
            // the config is identifiable (gw-ipsec-42) rather than a random UUID.
            let stableID = "gw-\(entry.protocolRaw)-\(entry.configID)"
            await appState.importConnection(
                name: entry.name,
                filename: "\(stableID).\(ext)",
                content: raw,
                intoConnectionID: targetConnectionID,
                configID: stableID
            )
            // Visible feedback (the import used to silently sit there).
            importedIDs.insert(entry.id)
            // Auto-close so the user lands back on the connections list
            // and sees the freshly-imported config.
            try await Task.sleep(nanoseconds: UInt64(1.0 * 1_000_000_000))
            dismiss()
        } catch is CancellationError {
            // Cancelled by the user, the sheet is already closing.
        } catch {
            self.error = error.localizedDescription
        }
    }
}
