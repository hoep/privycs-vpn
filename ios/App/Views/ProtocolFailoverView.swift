import SwiftUI
import PrivycsCore

/// Reorderable protocol-failover order — the default protocol pick when a
/// connection holds several protocols and none is explicitly active.
/// Mirrors Android's Settings "Protocol Failover Order" list (drag to
/// reorder). Persists to `AppSettings.protocolFailoverOrder`, which the
/// connect path consumes via `SavedConnection.resolvedActiveConfig`.
struct ProtocolFailoverView: View {
    @EnvironmentObject private var appState: AppState
    @State private var order: [VpnProtocol] = []

    var body: some View {
        CardList {
            Section {
                ForEach(order) { proto in
                    HStack(spacing: 12) {
                        #if !os(macOS)
                        Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
                        #endif
                        Image(proto.assetName)
                            .renderingMode(.template)
                            .resizable().scaledToFit()
                            .frame(width: 18, height: 18)
                            .foregroundStyle(proto.brandColor)
                        Text(proto.displayName)
                        Spacer()
                        #if os(macOS)
                        MoveButtons(index: order.firstIndex(of: proto) ?? 0, count: order.count, move: move)
                        #endif
                    }
                }
                .onMove(perform: move)
            } header: {
                #if os(macOS)
                Text("Order")
                #else
                Text("Drag to reorder")
                #endif
            } footer: {
                Text("When a connection holds several protocols and you haven't pinned one, the app connects with the first protocol in this list that the connection has. Default: AmneziaWG → WireGuard → OpenVPN → IPSec.")
            }
            Section {
                Button("Reset to default") { setOrder(VpnProtocol.defaultFailoverOrder) }
                    .pvcsRowButton()
            }
        }
        .navigationTitle(loc("Protocol Failover"))
        .navigationBarTitleDisplayMode(.inline)
        #if os(iOS)
        .toolbar { EditButton() }
        #endif
        .task {
            let stored = appState.settings.protocolFailoverOrder
            order = stored.isEmpty ? VpnProtocol.defaultFailoverOrder : completed(stored)
        }
    }

    /// Every protocol exactly once — a stored order may predate a protocol
    /// being added to the enum, so append any missing ones in default order.
    private func completed(_ stored: [VpnProtocol]) -> [VpnProtocol] {
        var out = stored
        for p in VpnProtocol.defaultFailoverOrder where !out.contains(p) { out.append(p) }
        return out
    }

    private func move(_ from: IndexSet, _ to: Int) {
        order.move(fromOffsets: from, toOffset: to)
        persist()
    }

    private func setOrder(_ new: [VpnProtocol]) {
        order = new
        persist()
    }

    private func persist() {
        var s = appState.settings
        s.protocolFailoverOrder = order
        appState.settings = s
        Task { try? await appState.settingsRepo.save(s) }
    }
}
