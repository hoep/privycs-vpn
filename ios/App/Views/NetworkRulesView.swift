import SwiftUI
import PrivycsCore
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// On-Demand & Network Rules screen. Mirror der Android v1.0.5.73+
/// + Desktop NetworkRulesView. Drei sections: Master Toggle, Rules-
/// Liste, Live-Eval-Card.
struct NetworkRulesView: View {
    @EnvironmentObject private var appState: AppState
    @State private var masterEnabled = true
    @State private var showAddRule = false
    @State private var locationAuthorized = true

    /// SSID/BSSID rules can only match when iOS hands out the Wi-Fi name, which
    /// requires location permission. networkType/any rules don't.
    private var hasWiFiNameRules: Bool {
        appState.rules.contains {
            $0.enabled && ($0.matchType == .ssidExact || $0.matchType == .ssidPattern || $0.matchType == .bssid)
        }
    }

    var body: some View {
        CardList {
            if hasWiFiNameRules && !locationAuthorized {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Location needed for Wi-Fi rules", systemImage: "exclamationmark.triangle.fill")
                            .font(PrivycsFont.ui(15, .semibold))
                            .foregroundStyle(PrivycsColor.error)
                        Text(pvcsSystemName(loc("Your rules match on a Wi-Fi network name (SSID/BSSID). iOS only reveals the Wi-Fi name when Location is allowed — without it these rules can never match and the VPN won't follow them. Grant Location to enable Wi-Fi-name rules.")))
                            .font(PrivycsFont.caption).foregroundStyle(.secondary)
                        Button("Open Settings") { openLocationSettings() }
                            .font(PrivycsFont.callout.weight(.semibold))
                    }
                    .padding(.vertical, 2)
                }
            }

            Section {
                Toggle("Auto-tunnel master", isOn: $masterEnabled)
                    .onChange(of: masterEnabled) { new in
                        Task {
                            var s = appState.settings
                            s.networkRulesEnabled = new
                            try? await appState.settingsRepo.save(s)
                            appState.settings = s
                            await appState.evaluateAndApplyRules()
                        }
                    }
            } footer: {
                Text("When off, no rule is evaluated — VPN is fully manual.")
            }

            Section("Rules (priority top-down)") {
                if appState.rules.isEmpty {
                    Text("No rules yet. Tap + to add.")
                        .foregroundStyle(.secondary)
                        .font(PrivycsFont.callout)
                } else {
                    ForEach(appState.rules) { rule in
                        ruleRow(rule)
                            .pvcsDeleteMenu {
                                if let i = appState.rules.firstIndex(where: { $0.id == rule.id }) {
                                    deleteRules(IndexSet(integer: i))
                                }
                            }
                    }
                    .onMove(perform: moveRules)
                    .onDelete(perform: deleteRules)
                }
            }

            Section("Current evaluation") {
                liveEvalCard
            }
        }
        .navigationTitle(loc("On-Demand & Network Rules"))
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .pvcsLeading) { EditButton() }
            #endif
            ToolbarItem(placement: .pvcsTrailing) {
                Button { showAddRule = true } label: { Image(systemName: "plus") }
            }
        }
        .sheet(isPresented: $showAddRule) {
            AddRuleSheet().environmentObject(appState)
        }
        .task {
            masterEnabled = appState.settings.networkRulesEnabled
            // Configuring SSID rules requires the Wi-Fi SSID, which iOS only
            // hands out once location is granted — prompt here so the app even
            // shows up under Settings ▸ Privacy ▸ Location Services.
            appState.ssidProvider.requestPermissionIfNeeded()
            locationAuthorized = appState.ssidProvider.isAuthorized
        }
        .onReceive(appState.ssidProvider.$authorizationStatus) { _ in
            locationAuthorized = appState.ssidProvider.isAuthorized
        }
    }

    private func openLocationSettings() {
        #if canImport(UIKit)
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
        #else
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }

    private func ruleRow(_ rule: NetworkRule) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(ruleName(rule)).font(PrivycsFont.body)
                Text(actionLabel(rule)).font(PrivycsFont.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { rule.enabled },
                set: { newVal in toggleRule(rule, enabled: newVal) }
            ))
            .labelsHidden()
            #if os(macOS)
            let index = appState.rules.firstIndex { $0.id == rule.id } ?? 0
            MoveButtons(index: index, count: appState.rules.count, move: moveRules)
            Button(role: .destructive) { deleteRules(IndexSet(integer: index)) } label: {
                Image(systemName: "trash").foregroundStyle(PrivycsColor.error)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("Delete"))
            #endif
        }
    }

    private func toggleRule(_ rule: NetworkRule, enabled: Bool) {
        var rules = appState.rules
        guard let idx = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[idx].enabled = enabled
        appState.rules = rules
        Task {
            try? await appState.rulesRepo.save(rules)
            await appState.onRulesChanged()
        }
    }

    private var liveEvalCard: some View {
        let engine = NetworkRulesEngine()
        let result = engine.evaluate(
            rules: appState.rules,
            state: appState.networkState,
            masterEnabled: masterEnabled
        )
        return VStack(alignment: .leading, spacing: 8) {
            Label(networkLabel(appState.networkState), systemImage: networkIcon(appState.networkState))
                .font(PrivycsFont.callout)
            Label(masterEnabled ? "Auto-tunnel: On" : "Auto-tunnel: Off", systemImage: "switch.2")
                .font(PrivycsFont.callout)
                .foregroundStyle(masterEnabled ? .primary : .secondary)
            Divider()
            Label(decisionLabel(result, master: masterEnabled), systemImage: "arrow.forward.circle")
                .font(PrivycsFont.callout.weight(.medium))
                .foregroundStyle(.tint)
        }
        .padding(.vertical, 4)
    }

    private func ruleName(_ rule: NetworkRule) -> String {
        if !rule.name.isEmpty { return rule.name }
        switch rule.matchType {
        case .any: return loc("Any network")
        case .networkType:
            switch rule.matchValue.lowercased() {
            case "wifi": return loc("Wi-Fi")
            case "mobile": return loc("Mobile")
            case "ethernet": return loc("Ethernet")
            case "wifi_mobile": return loc("Wi-Fi or Mobile")
            default: return loc("Any (online)")
            }
        case .ssidExact: return loc("Wi-Fi “\(rule.matchValue)”")
        case .ssidPattern: return loc("Wi-Fi like “\(rule.matchValue)”")
        case .bssid: return loc("BSSID \(rule.matchValue)")
        }
    }

    private func actionLabel(_ rule: NetworkRule) -> String {
        switch rule.action {
        case .noVpn: return loc("→ Disconnect VPN")
        case .connectActive: return loc("→ Connect active selection")
        case .connection: return loc("→ Connect to \(connectionName(rule.targetId))")
        case .pool: return loc("→ Activate pool \(poolName(rule.targetId))")
        }
    }

    private func connectionName(_ id: String) -> String {
        appState.connections.first { $0.id == id }?.name ?? String(id.prefix(8))
    }

    private func poolName(_ id: String) -> String {
        appState.pools.first { $0.id == id }?.name ?? String(id.prefix(8))
    }

    private func networkLabel(_ state: NetworkState) -> String {
        switch state.networkType {
        case .wifi: return state.ssid.isEmpty ? loc("Wi-Fi") : loc("Wi-Fi (\(state.ssid))")
        case .mobile: return loc("Mobile data")
        case .ethernet: return loc("Ethernet")
        case .none: return loc("No network")
        case .any: return loc("Network")
        }
    }

    private func networkIcon(_ state: NetworkState) -> String {
        switch state.networkType {
        case .wifi: return "wifi"
        case .mobile: return "antenna.radiowaves.left.and.right"
        case .ethernet: return "cable.connector"
        case .none: return "wifi.slash"
        case .any: return "network"
        }
    }

    private func decisionLabel(_ result: NetworkRulesEngine.Result, master: Bool) -> String {
        if !master { return loc("Manual control only — engine takes no action") }
        guard let rule = result.matchedRule else {
            return loc("No rule matches — engine takes no action")
        }
        // Show the actual decision the engine acts on (connect / disconnect /
        // switch target), not just "a rule matched".
        let action: String
        switch rule.action {
        case .noVpn:         action = loc("Disconnect")
        case .connectActive: action = loc("Connect")
        case .connection:    action = loc("Connect to \(connectionName(rule.targetId))")
        case .pool:          action = loc("Activate pool \(poolName(rule.targetId))")
        }
        return loc("Rule matches — engine acts: \(action)")
    }

    private func moveRules(_ source: IndexSet, _ dest: Int) {
        var rules = appState.rules
        rules.move(fromOffsets: source, toOffset: dest)
        appState.rules = rules
        Task { try? await appState.rulesRepo.save(rules); await appState.onRulesChanged() }
    }

    private func deleteRules(_ offsets: IndexSet) {
        var rules = appState.rules
        rules.remove(atOffsets: offsets)
        appState.rules = rules
        Task { try? await appState.rulesRepo.save(rules); await appState.onRulesChanged() }
    }
}
