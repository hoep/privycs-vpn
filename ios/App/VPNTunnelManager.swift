import CryptoKit
import Foundation
import NetworkExtension
import PrivycsCore

/// App-side wrapper um NEVPNManager + NETunnelProviderManager.
/// Steuert das Installieren der VPN-Profile (Personal-VPN-Prompt
/// beim ersten Connect) + Connect/Disconnect-Aktionen + State-
/// Observation.
///
/// Für IPSec wird NEVPNManager mit NEIKEv2VPNConfiguration
/// verwendet. Für WG/AWG/OVPN NETunnelProviderManager mit unserem
/// PrivycsPacketTunnelProvider als provider-bundle.
@MainActor
final class VPNTunnelManager: ObservableObject {

    @Published var status: VpnStatus = .disconnected

    /// Called once per protocol that FAILED to establish during a failover
    /// walk, so AppState can fold the outcome into the engine's adaptive (P4)
    /// stats. Success is recorded separately by AppState's status loop, so this
    /// fires only for failures (no double-count).
    var onConnectFailure: ((VpnProtocol) -> Void)?

    private var statusContinuations: [UUID: AsyncStream<VpnStatus>.Continuation] = [:]
    private var observer: NSObjectProtocol?

    // Active-target metadata, recorded on connect so refreshStatus can
    // build a complete VpnStatus (the system gives us connected-state
    // only; name/protocol/stats we track ourselves).
    private var activeConnectionName = ""
    private var activeConnectionID = ""
    private var activeProtocol: VpnProtocol?
    private var isPTPTunnel = false
    /// OpenVPN logins the user did not want saved, by OvpnLoginState.key.
    var sessionLogins: [String: (user: String, pass: String)] = [:]
    private var onDemandEnabled = false
    private var dnsOverride = ""
    /// Per-protocol MTU override for the current connect, already
    /// resolved by the caller down the chain pool > connection >
    /// global (same convention as `dnsOverride` above). Empty means
    /// inherit; an absent protocol key means inherit for that
    /// protocol. The per-protocol lookup happens at the point we
    /// build the provider configuration, because a failover can move
    /// us to a different protocol mid-connect and each one carries a
    /// different encapsulation overhead.
    private var mtuOverride: [String: Int] = [:]
    private var killSwitch = true
    /// The user's network rules, translated into system NEOnDemandRule
    /// objects at connect time so iOS enforces them while the app is
    /// suspended (the app-side engine only runs in the foreground).
    private var pendingRules: [NetworkRule] = []
    /// Poll loop that pulls PTP stats from the App Group store while up.
    private var pollTask: Task<Void, Never>?
    /// Cache of all saved PTP managers — refreshed from preferences whenever
    /// the system VPN status changes, so `refreshStatus` can derive state
    /// from the ACTUAL connection (incl. tunnels iOS brought up via on-demand
    /// that the app never started itself).
    private var managers: [NETunnelProviderManager] = []
    /// Keychain home for RFC 8784 PPK secrets. Apple's PPK API takes a
    /// persistent keychain reference, never the key itself, so the
    /// secret has to be an actual keychain item before the IKEv2
    /// configuration can point at it.
    private let ppkKeychain = PPKKeychainStore()

    // IPSec (IKEv2) traffic: NEVPNConnection has no byte API, so we sum the
    // 64-bit kernel counters of the tunnel's ipsec* interface(s). We do NOT try
    // to pick the one live interface — an IPSec→IPSec switch moves the tunnel
    // ipsec0→ipsec1 with the old one lingering, and guessing wrong left the
    // counter at 0. Instead keep a per-interface baseline (first-sight) and sum
    // each interface's GROWTH since the session started: the dying interface
    // contributes ~0, the live one the real session bytes.
    private var ipsecIfaceBase: [String: (rx: Int64, tx: Int64)] = [:]
    private var ipsecTrafficLogged = false
    // connectedDate of the session we last baselined. Advancing = a NEW IKE
    // session (incl. an IPSec→IPSec profile switch), so drop the per-interface
    // baselines and re-capture against the new session.
    private var ipsecSessionDate: Date?
    /// Saves the other protocols for the widget after a connect.
    private var preparation: Task<Void, Never>?
    /// A tunnel has just ended, see `waitForNameLookup`.
    private var tunnelEnded = false
    /// Counts stops asked for from outside, see `watchIKEv2`.
    private var userStops = 0

    init() {
        // System-side NEVPNStatusDidChange observer. CRITICAL: only re-derive
        // status from the ALREADY-CACHED managers here — do NOT reload from
        // preferences. Reloading per notification created fresh
        // NETunnelProviderManager/NEVPNConnection objects whose XPC sessions
        // leaked Mach ports → EXC_RESOURCE/PORT_SPACE crash (beta.22). Reading
        // a cached connection.status is cheap and allocates nothing. The cache
        // is (re)loaded only at launch + after explicit ops.
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshStatus()
        }
        Task { @MainActor in await reloadManagersAndRefresh() }   // one-time launch load
    }

    /// Reload all saved PTP managers and re-derive status from real system
    /// state. Allocates XPC sessions — call ONLY at launch + after explicit
    /// config ops (connect/disconnect/arm/disarm), NEVER from the status
    /// observer or a hot loop (that leaks Mach ports → crash).
    private func reloadManagersAndRefresh() async {
        managers = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
        refreshStatus()
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func observeStatus() -> AsyncStream<VpnStatus> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(4)) { continuation in
            self.statusContinuations[id] = continuation
            continuation.yield(self.status)
            continuation.onTermination = { _ in
                Task { @MainActor in self.statusContinuations.removeValue(forKey: id) }
            }
        }
    }

    /// Verbindet eine SavedConnection. Wählt den active config aus,
    /// installiert (oder reuses) ein NETunnelProviderManager-Profil,
    /// und startet den Tunnel. Wenn das active config IPSec ist,
    /// nimmt der NEVPNManager-IKEv2-Pfad statt PTP.
    /// `onDemand` = attach an NEOnDemandRule so iOS keeps the tunnel up /
    /// auto-reconnects on network change AND shows the system On-Demand
    /// toggle (Settings ▸ VPN ▸ (i)), like the WireGuard app. Gated by
    /// the app's auto-tunnel master (networkRulesEnabled).
    func connect(_ connection: SavedConnection, onDemand: Bool = false, dnsOverride: String = "",
                 failoverOrder: [VpnProtocol] = [], killSwitch: Bool = true,
                 rules: [NetworkRule] = [], engineOrder: [VpnProtocol]? = nil,
                 mtuOverride: [String: Int] = [:], automatic: Bool = false) async throws {
        // Build the ordered candidate configs for runtime auto-failover.
        //   • engineOrder set (Automatic protocol selection ON) → the engine's
        //     country/roaming/adaptive order, IGNORING the manual activeConfigID.
        //   • else → the explicit active pick leads, then the rest of the
        //     protocols in the effective failover order.
        // A single-config connection (or a synthesised pool member) yields ONE
        // candidate, so the loop runs once and behaves exactly like the prior
        // single-shot connect — pools keep their own member-failover in AppState.
        let candidates: [ProtocolConfig]
        if let eo = engineOrder {
            // Engine order already leads with the chosen protocol, so
            // orderedConfigs groups that protocol's configs first — same-
            // protocol-first holds.
            candidates = connection.orderedConfigs(order: eo)
        } else if let active = connection.resolvedActiveConfig(globalOrder: failoverOrder) {
            // Same-protocol-first: exhaust the active protocol's OTHER configs
            // (e.g. a second WireGuard endpoint) before switching protocol.
            // Promote the active protocol to the front of the order so its
            // siblings sort ahead of every other protocol; without this a
            // low-ranked active protocol would jump to a higher-ranked OTHER
            // protocol before trying its own siblings (the reported bug).
            let promoted = [active.protocol] + failoverOrder
            candidates = [active] + connection.orderedConfigs(order: promoted).filter { $0.id != active.id }
        } else {
            candidates = connection.orderedConfigs(order: failoverOrder)
        }
        guard !candidates.isEmpty else { throw VPNError.noConfig }

        // It saves the other protocols as disabled, and would switch off the one
        // that is started now.
        preparation?.cancel()
        await preparation?.value
        preparation = nil

        activeConnectionName = connection.name
        activeConnectionID = connection.id
        self.onDemandEnabled = onDemand
        self.dnsOverride = dnsOverride
        self.mtuOverride = MtuOverride.normalize(mtuOverride)
        self.killSwitch = killSwitch
        self.pendingRules = rules

        var lastError: Error?
        for (idx, candidate) in candidates.enumerated() {
            activeProtocol = candidate.protocol
            isPTPTunnel = candidate.protocol != .ipsec
            let isLast = idx == candidates.count - 1
            do {
                let config = try await CertRenewal.usable(candidate, connectionID: connection.id)
                let options = try loginOptions(connection, config, automatic: automatic)
                let conn: NEVPNConnection = config.protocol == .ipsec
                    ? try await connectViaIKEv2(connection: connection, config: config).connection
                    : try await connectViaPTP(connection: connection, config: config, options: options).connection
                // Last/only candidate → fire-and-forget exactly as before (start
                // returns, the health monitor catches any later drop). With more
                // candidates left, wait for the tunnel to actually establish and
                // fail over to the next protocol if it doesn't.
                // (`||` can't short-circuit an await — its RHS is a non-async
                // autoclosure — so evaluate the wait explicitly.)
                // IKEv2 (esp. with public-cert validation) can take longer to
                // establish than PTP and may blip through .disconnected during
                // the stale-config reload — give it more time + blip tolerance
                // so we don't falsely fail over to WireGuard.
                let waitTimeout: TimeInterval = config.protocol == .ipsec ? 30 : 12
                let established = isLast ? true : await waitForConnected(conn, timeout: waitTimeout)
                if established {
                    await reloadManagersAndRefresh()   // pick up the just-started manager
                    startPolling()
                    // Pre-build a ready-to-start manager for the connection's OTHER
                    // protocols so the widget can switch to any of them (incl.
                    // AmneziaWG/IPSec) without "connect it once in-app first".
                    // Detached so it doesn't delay the connect return.
                    let c = connection, ap = config.protocol
                    preparation = Task { await self.prepareSwitchManagers(c, activeProtocol: ap) }
                    return
                }
                if idx == 0, options != nil,
                   let p = OvpnCredentials.problem(fromError: TunnelStatsStore.read()?.lastError ?? "") {
                    TunnelStatsStore.clear()
                    await stopTunnelSessions(reload: false)
                    throw CredentialsNeeded(problem: p)
                }
                PrivycsLog.log("connect: \(config.protocol.rawValue) did not establish — failing over")
                onConnectFailure?(config.protocol)
                // The date explains more than a later attempt's timeout.
                if !(lastError is CertRenewal.Expired) { lastError = VPNError.tunnelDidNotEstablish(config.protocol) }
                // Mid-loop teardown: skip the XPC manager reload — the next
                // candidate reloads preferences itself, and a successful connect
                // reloads once. (Reduces the redundant per-candidate reload.)
                await stopTunnelSessions(reload: false, switching: true)
            } catch let needed as CredentialsNeeded {
                // The user chose this profile and is asked; no other one is
                // tried instead. Later candidates are skipped without asking.
                if idx == 0 { throw needed }
                PrivycsLog.log("connect: openvpn skipped — user name and password not saved")
                if lastError == nil { lastError = needed }
            } catch {
                PrivycsLog.log("connect: \(candidate.protocol.rawValue) start error: \(error.localizedDescription)")
                onConnectFailure?(candidate.protocol)
                if !(lastError is CertRenewal.Expired) { lastError = error }
                if !isLast { await stopTunnelSessions(reload: false, switching: true) }
            }
        }
        throw lastError ?? VPNError.noConfig
    }

    /// Poll an NE connection until it reaches `.connected` or the window
    /// elapses. Returns early-false if it went active (connecting/reasserting)
    /// and then dropped back to disconnected — a real failure — so failover
    /// doesn't burn the whole window on an obviously-dead endpoint.
    private func waitForConnected(_ conn: NEVPNConnection, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var sawActivity = false
        var downStreak = 0
        while Date() < deadline {
            switch conn.status {
            case .connected: return true
            case .connecting, .reasserting: sawActivity = true; downStreak = 0
            case .disconnected, .invalid:
                if sawActivity {
                    // Tolerate a transient blip (IKEv2 stale-config reload bounces
                    // through .disconnected); only treat as failed once it
                    // persists (~1.2s) so we don't fail over a tunnel that's
                    // about to come up.
                    downStreak += 1
                    if downStreak >= 4 { return false }
                }
            default: break
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return conn.status == .connected
    }

    /// System-level on-demand rules. Translates the user's NetworkRules into
    /// `NEOnDemandRule` objects so iOS enforces them in the NE daemon even
    /// while the app is suspended/asleep (the app-side engine in AppState
    /// only runs in the foreground).
    ///
    /// Faithful mirror of `NetworkRulesEngine`: first-match-wins in priority
    /// order. The rule set is COMPLETE (every net → explicit Connect or
    /// Disconnect, never Ignore — WireGuard-exact); the terminal default is
    /// blocklist/allowlist-aware (see bottom of this function). iOS' NE daemon
    /// evaluates these rules in the background (incl. reliable SSID matching),
    /// so SSID-based automation works fg AND bg without the app polling.
    ///
    /// A single manager's on-demand can only Connect/Disconnect/Ignore ITS OWN
    /// tunnel — the one we're arming (`activeConnectionID`). So each app rule
    /// is mapped to what should happen to THIS connection on the matched net:
    ///   • .noVpn                          → Disconnect (trusted network)
    ///   • .connectActive                  → Connect (this IS the active conn)
    ///   • .connection where target == self → Connect
    ///   • .connection where target != self → Disconnect (a different conn wins)
    ///   • .pool                           → Disconnect (pools rotate — the
    ///                                        foreground engine owns pool switch)
    /// Match types `.ssidPattern` (glob) and `.bssid` can't be expressed as a
    /// NEOnDemandRule (only exact SSID list + interface type) → skipped, so
    /// they stay foreground-only (AppState.evaluateAndApplyRules).
    private func onDemandRuleSet() -> [NEOnDemandRule] {
        var out: [NEOnDemandRule] = []
        // Iterate in ARRAY order — that is the real priority (the UI lists
        // "Rules (priority top-down)" and reorders the array; NetworkRulesEngine
        // evaluates `for rule in rules` in array order too). Do NOT sort by the
        // `priority` field: the UI's move/reorder updates the array but NOT the
        // stored `priority`, so a priority-sort scrambled the order — the
        // bottom "Always on" Connect(.any) landed ahead of a top
        // "SSID X → disconnect" rule, so iOS connected on X regardless. Array
        // order keeps iOS first-match identical to the foreground engine.
        for rule in pendingRules where rule.enabled {
            // What should happen to the connection we're arming, on a match?
            let connectThis: Bool
            switch rule.action {
            case .noVpn:         connectThis = false
            case .connectActive: connectThis = true
            case .connection:    connectThis = (rule.targetId == activeConnectionID)
            case .pool:          connectThis = false
            }
            func mk() -> NEOnDemandRule {
                connectThis ? NEOnDemandRuleConnect() : NEOnDemandRuleDisconnect()
            }
            switch rule.matchType {
            case .ssidExact:
                guard !rule.matchValue.isEmpty else { continue }
                let r = mk()
                r.interfaceTypeMatch = .wiFi
                r.ssidMatch = [rule.matchValue]
                out.append(r)
            case .networkType:
                let r = mk()
                r.interfaceTypeMatch = Self.onDemandInterface(rule.matchValue)
                out.append(r)
            case .any:
                let r = mk()
                r.interfaceTypeMatch = .any
                out.append(r)
            case .ssidPattern, .bssid:
                continue   // not expressible as NEOnDemandRule — foreground-only
            }
        }
        // Terminal rule — WireGuard-exact COMPLETE rule set: every network maps
        // to an explicit Connect or Disconnect (WG never uses Ignore). The
        // default for otherwise-unmatched nets mirrors WG's two modes:
        //   • Only "no-VPN" rule(s), NO connect rule ⇒ BLOCKLIST: VPN ON
        //     everywhere except the listed nets → Connect(.any) terminal
        //     (exactly WG's "exceptSpecificSSIDs"). A lone "disconnect on SSID
        //     X" rule therefore means "VPN on, but not on X".
        //   • A connect rule present, OR no rules at all ⇒ ALLOWLIST: VPN only
        //     where a Connect rule matched → Disconnect(.any) terminal. (No
        //     rules ⇒ off, so the master toggle alone never auto-connects
        //     everywhere — that was the old "connects no matter the rules".)
        let enabled = pendingRules.filter { $0.enabled }
        let hasConnect = enabled.contains {
            $0.action == .connectActive || $0.action == .connection || $0.action == .pool
        }
        // Only EXPRESSIBLE no-VPN rules flip the terminal to blocklist-connect.
        // A glob/BSSID no-VPN rule isn't encoded as a NEOnDemandRule (the
        // foreground engine handles it), so it must NOT make iOS connect on the
        // very net it can't exclude.
        let hasNoVpn = enabled.contains {
            $0.action == .noVpn && $0.matchType != .ssidPattern && $0.matchType != .bssid
        }
        let terminal: NEOnDemandRule = (hasNoVpn && !hasConnect)
            ? NEOnDemandRuleConnect() : NEOnDemandRuleDisconnect()
        terminal.interfaceTypeMatch = .any
        out.append(terminal)
        return out
    }

    /// Does the current ruleset ever bring the tunnel UP? True iff there is at
    /// least one Connect-producing rule (allowlist) or an expressible no-VPN
    /// rule that flips the terminal to Connect(.any) (blocklist). When FALSE the
    /// only on-demand outcome is "Disconnect everywhere" — and enabling
    /// on-demand then makes iOS' NE daemon immediately tear down a manually
    /// started tunnel while never auto-connecting anything useful. That is the
    /// trap a fresh user hits with the master toggle ON but no rules yet: the
    /// Connect button looks broken because on-demand kills the session. So when
    /// this is false, callers MUST leave on-demand disabled — the master toggle
    /// alone, with no actionable rule, must never sabotage a manual connect.
    private func onDemandWouldConnect() -> Bool {
        let enabled = pendingRules.filter { $0.enabled }
        let hasConnect = enabled.contains {
            $0.action == .connectActive || $0.action == .connection || $0.action == .pool
        }
        let hasNoVpn = enabled.contains {
            $0.action == .noVpn && $0.matchType != .ssidPattern && $0.matchType != .bssid
        }
        return hasConnect || hasNoVpn
    }

    /// Map a network-type matchValue to an on-demand interface type.
    /// `ethernet` collapses to `.any` (no iOS ethernet on-demand interface).
    private static func onDemandInterface(_ v: String) -> NEOnDemandRuleInterfaceType {
        switch v.lowercased() {
        case "wifi":             return .wiFi
        case "mobile", "cellular":
            #if os(macOS)
            return .any   // no cellular interface on macOS
            #else
            return .cellular
            #endif
        default:                 return .any
        }
    }

    /// Stop the running tunnel session(s) WITHOUT touching on-demand — the
    /// WireGuard-app manual-disconnect model: on-demand stays armed so iOS
    /// reconnects where a connect rule applies (and the iOS Settings toggle
    /// keeps respecting the rules). Pause/master-off disarm explicitly via
    /// `disarmOnDemand()`.
    /// `switching`: another tunnel is started next, so return only once this one
    /// is down (see `waitUntilDown`).
    func stopTunnel(switching: Bool = false) async {
        userStops += 1
        await stopTunnelSessions(reload: true, switching: switching)
    }

    /// True while a tunnel of this connection is being established.
    func isStarting(_ connectionID: String) -> Bool {
        guard activeConnectionID == connectionID else { return false }
        return (managers.map(\.connection) + [NEVPNManager.shared().connection])
            .contains { $0.status == .connecting || $0.status == .reasserting }
    }

    nonisolated private static func isDown(_ conn: NEVPNConnection) -> Bool {
        conn.status == .disconnected || conn.status == .invalid
    }

    /// `stopVPNTunnel()` returns at once, while the tunnel still takes a moment to
    /// end. A start in that time is swallowed or ended along with the old tunnel;
    /// the app then waited for a connection that never came and went through the
    /// other servers and protocols.
    private func waitUntilDown(_ conns: [NEVPNConnection]) async {
        let waiting = conns.filter { !Self.isDown($0) }
        guard !waiting.isEmpty else { return }
        tunnelEnded = true
        let start = Date()
        while waiting.contains(where: { !Self.isDown($0) }), Date().timeIntervalSince(start) < 10 {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let seconds = String(format: "%.1f", Date().timeIntervalSince(start))
        PrivycsLog.log(waiting.allSatisfy(Self.isDown) ? "switch: old tunnel down after \(seconds)s"
                                                       : "switch: old tunnel still not down after \(seconds)s")
    }

    /// The DNS servers of the ended tunnel can linger for a moment, and the next
    /// one has to look up its server.
    private func waitForNameLookup(_ server: String) async {
        guard tunnelEnded else { return }
        tunnelEnded = false
        let host = PoolProbe.stripPortIfPresent(server)
        guard !host.isEmpty, !PoolProbe.isBareIP(host) else { return }
        for attempt in 1...3 {
            if await PoolProbe.resolve(host: host, timeout: 1) == nil { return }
            PrivycsLog.log("switch: name lookup not back yet (\(attempt))")
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    /// Stop the running session(s) and reset session state. `reload` controls
    /// the trailing `reloadManagersAndRefresh()` (an XPC preference reload):
    ///   • true  — public teardown (manual disconnect / pause / protocol-switch
    ///     / rule disconnect): refresh the cached managers so status reflects
    ///     the now-down tunnel.
    ///   • false — mid-failover-loop teardown in `connect()`: the very next
    ///     candidate's connectVia*/start reloads preferences anyway, and the
    ///     on-success branch reloads once; skipping the per-candidate reload
    ///     avoids a redundant XPC round-trip in the failover walk.
    /// `switching` also disarms on-demand on what is running, or the system would
    /// bring the old tunnel straight back up; the next connect arms it again.
    private func stopTunnelSessions(reload: Bool, switching: Bool = false) async {
        pollTask?.cancel()
        pollTask = nil
        let ptp = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
        let ike = NEVPNManager.shared()
        if switching { try? await ike.loadFromPreferences() }
        let all: [NEVPNManager] = ptp + [ike]
        let running = all.filter { !Self.isDown($0.connection) }
        if switching {
            for m in running where m.isOnDemandEnabled {
                m.isOnDemandEnabled = false
                try? await m.saveToPreferences()
            }
        }
        for m in all { m.connection.stopVPNTunnel() }
        if switching { await waitUntilDown(running.map(\.connection)) }
        TunnelStatsStore.clear()
        activeProtocol = nil
        isPTPTunnel = false
        ipsecIfaceBase.removeAll()
        ipsecSessionDate = nil
        ipsecTrafficLogged = false
        if reload { await reloadManagersAndRefresh() }
    }

    /// Enforce a SINGLE active VPN before starting one: disable every manager
    /// that isn't the one we're about to bring up. iOS happily keeps multiple
    /// managers `isEnabled` + on-demand-armed at once — so a stale WireGuard
    /// NETunnelProviderManager (armed from a prior session) fires while we bring
    /// up the IPSec NEVPNManager → "both start at the same time". This also made
    /// switching between IPSec profiles look broken: the injector overwrites the
    /// single NEVPNManager slot fine, but a still-armed WG manager raced it.
    /// Called from connectViaPTP / connectViaIKEv2 before arming the active one.
    private func deactivateOtherManagers(active: VpnProtocol, activeName: String, server: String) async {
        var ending: [NEVPNConnection] = []
        let mgrs = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
        for m in mgrs {
            // Keep the active PTP manager (matched by name) armed; disable all
            // other PTP managers, and ALL PTP managers when IPSec is active.
            if active != .ipsec, m.localizedDescription == activeName {
                if m.connection.status == .disconnecting { ending.append(m.connection) }
                continue
            }
            let st = m.connection.status
            if !Self.isDown(m.connection) { ending.append(m.connection) }
            if m.isEnabled || m.isOnDemandEnabled || st == .connected || st == .connecting || st == .reasserting {
                // Disarm on-demand + disable AND SAVE *before* stopping. Stopping
                // an on-demand-armed tunnel makes iOS re-trigger it on the route
                // change our other tunnel causes — so it'd come right back up and
                // fight the VPN we're starting. Save first → no auto-restart.
                m.isOnDemandEnabled = false
                m.isEnabled = false
                try? await m.saveToPreferences()
                m.connection.stopVPNTunnel()
            }
        }
        // Disable the IPSec personal VPN when starting a PTP tunnel (the reverse
        // — disabling PTP when IPSec is active — is the loop above).
        if active != .ipsec {
            let ike = NEVPNManager.shared()
            try? await ike.loadFromPreferences()
            let st = ike.connection.status
            if !Self.isDown(ike.connection) { ending.append(ike.connection) }
            #if os(macOS)
            // Every save can make macOS ask for an administrator, so save only
            // to disarm on-demand. A stopped profile may stay enabled.
            if ike.isOnDemandEnabled {
                ike.isOnDemandEnabled = false
                try? await ike.saveToPreferences()
            }
            if st == .connected || st == .connecting || st == .reasserting { ike.connection.stopVPNTunnel() }
            #else
            if ike.isEnabled || ike.isOnDemandEnabled || st == .connected || st == .connecting || st == .reasserting {
                ike.isOnDemandEnabled = false
                ike.isEnabled = false
                try? await ike.saveToPreferences()
                ike.connection.stopVPNTunnel()
            }
            #endif
        } else if NEVPNManager.shared().connection.status == .disconnecting {
            ending.append(NEVPNManager.shared().connection)
        }
        await waitUntilDown(ending)
        await waitForNameLookup(server)
    }

    /// Remove the OS-level VPN configuration(s) for a deleted connection so they
    /// don't orphan in iOS Settings ▸ VPN after the user deletes the connection
    /// in-app. PTP protocols (WG/AWG/OpenVPN) use a per-connection
    /// NETunnelProviderManager matched by `localizedDescription`; IPSec uses the
    /// shared NEVPNManager personal-VPN slot. Best-effort + idempotent.
    /// `otherIPSecConnectionsRemain` — true when at least one OTHER saved
    /// connection still has an IPSec config. All IPSec connections share the
    /// SINGLE NEVPNManager personal-VPN slot (matched only by name), so removing
    /// it on delete would wipe the slot another IPSec connection depends on the
    /// next time it connects. Only tear the IKEv2 slot down when no other IPSec
    /// connection is left AND the slot's name matches the deleted one.
    func removeOSConfigs(connectionName: String, otherIPSecConnectionsRemain: Bool = false) async {
        let mgrs = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
        // Per-protocol managers are named "<connection> · <Protocol>" — remove
        // every one for this connection (plus the legacy bare-name manager).
        let prefix = "\(connectionName) · "
        for m in mgrs where (m.localizedDescription == connectionName
            || (m.localizedDescription?.hasPrefix(prefix) ?? false)) {
            try? await m.removeFromPreferences()
        }
        if !otherIPSecConnectionsRemain {
            let ike = NEVPNManager.shared()
            try? await ike.loadFromPreferences()
            if ike.localizedDescription == connectionName {
                try? await ike.removeFromPreferences()
            }
        }
        await reloadManagersAndRefresh()
    }

    /// While a tunnel is up, poll the App Group stats store (PTP) once
    /// a second so the Connect screen shows live throughput. IKEv2 has
    /// no public byte API, so its rx/tx stay 0 (matches the Android
    /// limitation for the system-IKEv2 path).
    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await MainActor.run { self?.refreshStatus() }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    // MARK: — Private

    /// Start the tunnel with the WireGuard-app's stale-config retry. The very
    /// first `startVPNTunnel()` after a fresh `saveToPreferences()` frequently
    /// throws `NEVPNError.configurationStale`/`.configurationInvalid`; the OS
    /// needs the manager reloaded before it accepts the start. WG retries up to
    /// 8× (reload → retry). Without this a fresh connect/auto-arm silently fails
    /// — a prime cause of "doesn't connect in doze".
    private func startTunnelRetrying(_ mgr: NEVPNManager, options: [String: NSObject]? = nil,
                                     attempt: Int = 0) async throws {
        do {
            try mgr.connection.startVPNTunnel(options: options)
        } catch let err as NEVPNError where
            (err.code == .configurationStale || err.code == .configurationInvalid) && attempt < 8 {
            PrivycsLog.log("startTunnel stale/invalid (attempt \(attempt)) — reloading + retrying")
            try await mgr.loadFromPreferences()
            try await startTunnelRetrying(mgr, options: options, attempt: attempt + 1)
        } catch {
            throw error
        }
    }

    /// The login for the tunnel, or nil if the profile needs none. Without it
    /// the server never answers, so look first.
    private func loginOptions(_ connection: SavedConnection, _ config: ProtocolConfig,
                              automatic: Bool) throws -> [String: NSObject]? {
        guard config.protocol == .openvpn else { return nil }
        let auth = OvpnCredentials.split(config.configContent).auth
        guard auth.needed else { return nil }
        let key = OvpnLoginState.key(connectionID: connection.id, configID: config.id)
        let login = sessionLogins[key] ?? (user: auth.user, pass: auth.pass)
        let refused = automatic && OvpnLoginState.isRefused(key)
        if login.user.isEmpty || refused {
            throw CredentialsNeeded(problem: .init(rejected: !login.user.isEmpty,
                                                   connectionID: connection.id, configID: config.id))
        }
        OvpnLoginState.reset(key)
        TunnelStatsStore.clear()   // an old rejection must not count for this start
        return ["ovpn_user": login.user as NSString, "ovpn_pass": login.pass as NSString]
    }

    private func loginNotice(_ connection: SavedConnection, _ config: ProtocolConfig) -> String {
        config.wantsLogin ? loc("“\(connection.name)” needs a user name and password to connect.") : ""
    }

    @discardableResult
    private func connectViaPTP(connection: SavedConnection, config: ProtocolConfig,
                               options: [String: NSObject]?) async throws -> NETunnelProviderManager {
        // Per-protocol manager: ONE NETunnelProviderManager per (connection,
        // protocol) — named distinctly — so the widget can switch protocols by
        // stop+start (no reconfigure, which the widget extension can't do).
        let mgrName = TunnelProviderConfig.ptpManagerName(
            connectionName: connection.name, protocolRaw: config.protocol.rawValue)
        // Single active VPN: turn off the IPSec slot + every other PTP manager.
        await deactivateOtherManagers(active: config.protocol, activeName: mgrName, server: config.serverAddress)
        let mgrs = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
        let mgr = mgrs.first { $0.localizedDescription == mgrName } ?? NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = TunnelProviderConfig.bundleIdentifier
        proto.serverAddress = config.serverAddress
        proto.providerConfiguration = TunnelProviderConfig.make(
            protocolRaw: config.protocol.rawValue,
            configContent: config.configContent,
            connectionId: connection.id,
            configId: config.id,
            dnsOverride: dnsOverride,
            killSwitch: killSwitch,
            mtuOverride: resolvedMTU(for: config.protocol),
            loginNotice: loginNotice(connection, config)
        )
        applyKillSwitch(proto)
        mgr.protocolConfiguration = proto
        mgr.localizedDescription = mgrName
        mgr.isEnabled = true
        if onDemandEnabled && onDemandWouldConnect() {
            mgr.onDemandRules = onDemandRuleSet()
            mgr.isOnDemandEnabled = true
        } else {
            // Master toggle off, OR on but no rule that ever connects: never
            // arm a Disconnect-only ruleset — it would kill this manual connect.
            mgr.isOnDemandEnabled = false
        }
        try await mgr.saveToPreferences()
        try await mgr.loadFromPreferences()
        try await startTunnelRetrying(mgr, options: options)
        return mgr
    }

    /// Disarm persistent on-demand on every saved manager (master toggle off,
    /// or manual disconnect in mode A) so iOS stops auto-connecting — without
    /// deleting the saved configuration.
    func disarmOnDemand() async {
        let mgrs = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
        for m in mgrs where m.isOnDemandEnabled {
            m.isOnDemandEnabled = false
            try? await m.saveToPreferences()
        }
        let ike = NEVPNManager.shared()
        try? await ike.loadFromPreferences()
        if ike.isOnDemandEnabled { ike.isOnDemandEnabled = false; try? await ike.saveToPreferences() }
        await reloadManagersAndRefresh()
        PrivycsLog.log("on-demand disarmed (all managers)")
    }

    /// Persist the on-demand configuration (isOnDemandEnabled + faithful
    /// rules) on the connection's saved manager WITHOUT starting the tunnel.
    /// Keeps on-demand armed so iOS — and the iOS Settings VPN toggle —
    /// respect the rules even when the app isn't running, and the
    /// block-until-connect kill switch is armed where a connect rule applies.
    /// PTP only (WG/AWG/OVPN); IPSec/pools are not pre-armed.
    func armOnDemand(_ connection: SavedConnection, dnsOverride: String,
                     killSwitch: Bool, rules: [NetworkRule],
                     mtuOverride: [String: Int] = [:]) async throws {
        guard let config = connection.resolvedActiveConfig(), config.protocol != .ipsec else { return }
        // Identity drives onDemandRuleSet's per-connection mapping.
        activeConnectionID = connection.id
        activeConnectionName = connection.name
        self.dnsOverride = dnsOverride
        self.mtuOverride = MtuOverride.normalize(mtuOverride)
        self.killSwitch = killSwitch
        self.pendingRules = rules
        let mgrName = TunnelProviderConfig.ptpManagerName(
            connectionName: connection.name, protocolRaw: config.protocol.rawValue)
        let mgrs = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
        let mgr = mgrs.first { $0.localizedDescription == mgrName } ?? NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = TunnelProviderConfig.bundleIdentifier
        proto.serverAddress = config.serverAddress
        proto.providerConfiguration = TunnelProviderConfig.make(
            protocolRaw: config.protocol.rawValue,
            configContent: config.configContent,
            connectionId: connection.id,
            configId: config.id,
            dnsOverride: dnsOverride,
            killSwitch: killSwitch,
            mtuOverride: resolvedMTU(for: config.protocol),
            loginNotice: loginNotice(connection, config)
        )
        applyKillSwitch(proto)
        mgr.protocolConfiguration = proto
        mgr.localizedDescription = mgrName
        mgr.isEnabled = true
        if onDemandWouldConnect() {
            mgr.onDemandRules = onDemandRuleSet()
            mgr.isOnDemandEnabled = true
        } else {
            // No actionable rule (only "Disconnect everywhere"): arming would
            // block all traffic via on-demand and never auto-connect — leave it
            // disabled so the user can still connect manually.
            mgr.isOnDemandEnabled = false
        }
        try await mgr.saveToPreferences()
        await reloadManagersAndRefresh()
        PrivycsLog.log("on-demand armed (persistent config) — \(connection.name), rules=\(rules.count), enabled=\(onDemandWouldConnect())")
    }

    @discardableResult
    private func connectViaIKEv2(connection: SavedConnection, config: ProtocolConfig) async throws -> NEVPNManager {
        // Parse the gateway's .sswan JSON profile into IKEv2 attributes.
        let profile = try SswanProfile.parse(config.configContent)

        // Reset the IPSec traffic baselines for the new session. buildIKEv2Status
        // re-captures a per-ipsec-interface baseline and sums growth (also re-armed
        // by a connectedDate change, so a switch that bypasses this path is covered).
        ipsecIfaceBase.removeAll()
        ipsecSessionDate = nil
        ipsecTrafficLogged = false

        // Single active VPN: turn off every PTP manager so a stale on-demand-
        // armed WireGuard doesn't start alongside this IPSec tunnel.
        await deactivateOtherManagers(active: .ipsec, activeName: connection.name, server: profile.remote.addr)

        let mgr = NEVPNManager.shared()
        try await mgr.loadFromPreferences()

        #if os(macOS)
        if let started = try await startSavedIKEv2(mgr, connection: connection, config: config, profile: profile) {
            return started
        }
        Self.savedIKEv2 = nil
        #endif

        let proto = try makeIKEv2Proto(profile)

        // Diagnostic: the most common IKEv2 failure on iOS is server-cert
        // validation — a self-signed gateway CA is trusted by Android's
        // strongSwan but NOT auto-trusted by iOS NEVPNManager (which checks
        // the system trust store). Log key params so a failed connect can be
        // traced from the device log.
        PrivycsLog.log("IPSec/IKEv2 connecting — server=\(profile.remote.addr) remoteID=\(proto.remoteIdentifier ?? "?") cert=\(profile.pkcs12Data != nil)")

        mgr.protocolConfiguration = proto
        mgr.localizedDescription = connection.name
        mgr.isEnabled = true
        if onDemandEnabled && onDemandWouldConnect() {
            mgr.onDemandRules = onDemandRuleSet()
            mgr.isOnDemandEnabled = true
        } else {
            // Master toggle off, OR on but no rule that ever connects: never
            // arm a Disconnect-only ruleset — it would kill this manual connect.
            mgr.isOnDemandEnabled = false
        }
        try await mgr.saveToPreferences()
        #if os(macOS)
        Self.savedIKEv2 = ikev2Fingerprint(connection, config)
        #endif
        try await mgr.loadFromPreferences()
        try await startTunnelRetrying(mgr)
        #if os(macOS)
        watchIKEv2(mgr, profile: profile)
        #endif
        return mgr
    }

    #if os(macOS)
    /// Learns from how the connect ends. After a failure the next one writes the
    /// profile again, in case it is damaged. Still connecting is no failure: a
    /// question from macOS may be waiting for an answer.
    private func watchIKEv2(_ mgr: NEVPNManager, profile: SswanProfile) {
        let byReference = MacIdentity.savedByReference
        let stops = userStops
        Task {
            let connected = await waitForConnected(mgr.connection, timeout: 30)
            // Stopped or switched meanwhile: says nothing about the profile.
            if !connected, stops != userStops { return }
            if !connected {
                let st = mgr.connection.status
                if st == .connecting || st == .reasserting { return }
                Self.savedIKEv2 = nil
            }
            if byReference, let p12 = profile.pkcs12Data {
                MacIdentity.record(p12: p12, connected: connected)
            }
        }
    }

    /// Fingerprint of the IPSec profile that was last saved to the system.
    private static var savedIKEv2: String? {
        get { UserDefaults.standard.string(forKey: "ikev2_saved_profile") }
        set { UserDefaults.standard.set(newValue, forKey: "ikev2_saved_profile") }
    }

    /// Everything `makeIKEv2Proto` depends on. Only the hash is stored.
    private func ikev2Fingerprint(_ connection: SavedConnection, _ config: ProtocolConfig) -> String {
        let text = "2|\(killSwitch)|\(connection.name)|\(config.configContent)"
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Start the profile that is already in the system, or nil if it has to be
    /// written. Without a reference (see `MacIdentity`) writing asks for an
    /// administrator each time.
    private func startSavedIKEv2(_ mgr: NEVPNManager, connection: SavedConnection, config: ProtocolConfig,
                                 profile: SswanProfile) async throws -> NEVPNManager? {
        guard Self.savedIKEv2 == ikev2Fingerprint(connection, config),
              mgr.localizedDescription == connection.name,
              let saved = mgr.protocolConfiguration as? NEVPNProtocolIKEv2,
              saved.serverAddress == profile.remote.addr else { return nil }
        let arm = onDemandEnabled && onDemandWouldConnect()
        let rules = arm ? onDemandRuleSet() : []
        let sameRules = !arm || Self.describe(mgr.onDemandRules ?? []) == Self.describe(rules)
        if mgr.isEnabled && mgr.isOnDemandEnabled == arm && sameRules {
            PrivycsLog.log("IPSec/IKEv2 connecting — saved profile reused")
        } else {
            mgr.isEnabled = true
            if arm { mgr.onDemandRules = rules }
            mgr.isOnDemandEnabled = arm
            try await mgr.saveToPreferences()
            try await mgr.loadFromPreferences()
            PrivycsLog.log("IPSec/IKEv2 connecting — saved profile reused, on-demand updated")
        }
        do {
            try await startTunnelRetrying(mgr)
        } catch {
            PrivycsLog.log("IPSec/IKEv2: saved profile did not start — writing it again")
            return nil
        }
        watchIKEv2(mgr, profile: profile)
        return mgr
    }

    private static func describe(_ rules: [NEOnDemandRule]) -> [String] {
        rules.map { "\($0.action.rawValue)|\($0.interfaceTypeMatch.rawValue)|\($0.ssidMatch ?? [])" }
    }
    #endif

    /// Build the IKEv2 protocol config from a parsed .sswan profile. Shared by
    /// connectViaIKEv2 (the active connect) and prepareSwitchManagers (pre-loading
    /// the IPSec slot so the widget can switch to it). Crypto matches the gateway:
    /// AES-256-CBC + SHA256 + DH group 14.
    private func makeIKEv2Proto(_ profile: SswanProfile) throws -> NEVPNProtocolIKEv2 {
        let proto = NEVPNProtocolIKEv2()
        proto.serverAddress = profile.remote.addr
        proto.remoteIdentifier = profile.resolvedRemoteIdentifier
        if let localID = profile.local.id, !localID.isEmpty { proto.localIdentifier = localID }
        guard let p12 = profile.pkcs12Data else { throw SswanError.missingCertificate }
        proto.authenticationMethod = .certificate
        #if os(macOS)
        let byReference = MacIdentity.apply(proto, p12: p12, password: profile.local.p12Password)
        PrivycsLog.log("IPSec/IKEv2: certificate \(byReference ? "by reference" : "as data, macOS may ask for an administrator")")
        #else
        proto.identityData = p12
        proto.identityDataPassword = profile.local.p12Password
        #endif
        proto.useExtendedAuthentication = false
        proto.useConfigurationAttributeInternalIPSubnet = false
        proto.disableMOBIKE = false
        proto.disableRedirect = false
        proto.enablePFS = true
        proto.deadPeerDetectionRate = .medium
        let ike = proto.ikeSecurityAssociationParameters
        ike.encryptionAlgorithm = .algorithmAES256
        ike.integrityAlgorithm = .SHA256
        ike.diffieHellmanGroup = .group14
        let esp = proto.childSecurityAssociationParameters
        esp.encryptionAlgorithm = .algorithmAES256
        esp.integrityAlgorithm = .SHA256
        esp.diffieHellmanGroup = .group14
        try applyPPK(proto, profile: profile)
        applyKillSwitch(proto)
        return proto
    }

    /// Apply the profile's RFC 8784 Postquantum Preshared Key, if it has one.
    ///
    /// The gateway emits `ppk_id` + `ppk_psk` for a `pq_safe` interface AND
    /// writes `ppk_required = yes` into both auth blocks of its own config.
    /// That makes this mandatory on the server side: a client that cannot
    /// present the key is rejected during IKE_AUTH. So there is no quiet
    /// fallback here — either the PPK goes in, or the connect fails with a
    /// message that says why.
    ///
    /// Apple's API takes a persistent keychain reference rather than the key
    /// itself (see `PPKKeychainStore`), and it exists only from iOS 18 /
    /// macOS 15 / tvOS 18. On anything older a `pq_safe` profile simply
    /// cannot connect, whatever we do, so we say so instead of letting the
    /// server produce an opaque refusal.
    ///
    /// Note on rotation: every path that reaches here (`connectViaIKEv2` and
    /// `prepareSwitchManagers`) rebuilds the protocol object from the profile
    /// and then saves it, so a rotated PPK is picked up by construction. On
    /// macOS a saved profile is reused, but `ikev2Fingerprint` covers the whole
    /// profile including the PPK, so a rotated one is written again.
    private func applyPPK(_ proto: NEVPNProtocolIKEv2, profile: SswanProfile) throws {
        guard let ppk = try profile.ppkMaterial() else { return }
        if #available(iOS 18.0, macOS 15.0, tvOS 18.0, *) {
            let reference = try ppkKeychain.persistentReference(for: ppk)
            let cfg = NEVPNIKEv2PPKConfiguration(
                identifier: ppk.identifier, keychainReference: reference)
            // Default is already YES; explicit because it is the whole point
            // — it mirrors the server's `ppk_required = yes`.
            cfg.isMandatory = true
            proto.ppkConfiguration = cfg
            // The identifier is sent in the clear in the PPK_IDENTITY notify,
            // so logging it is harmless. The key itself is never logged.
            PrivycsLog.log("IPSec/IKEv2: post-quantum PPK applied (id=\(ppk.identifier))")
        } else {
            throw VPNError.ppkRequiresNewerOS
        }
    }

    /// Apply the REAL OS-level kill switch to a VPN protocol configuration.
    /// `includeAllNetworks` makes the OS route ALL traffic through the tunnel
    /// AND drop traffic whenever the tunnel is not up — the genuine "nothing
    /// leaves outside the VPN" guarantee. The previous build only re-injected
    /// an IPv6 AllowedIPs route, which did NOT block on tunnel drop / before
    /// connect (audit finding 2026-06-18: "Kill Switch" was a misnomer).
    /// `excludeLocalNetworks` keeps the LAN reachable. Applied to both the
    /// NETunnelProviderProtocol (WG/AWG/OpenVPN) and the NEVPNProtocolIKEv2
    /// (IPSec) configs, only when the user enabled the kill switch.
    private func applyKillSwitch(_ proto: NEVPNProtocol) {
        guard killSwitch else { return }
        proto.includeAllNetworks = true
        proto.excludeLocalNetworks = true
    }

    /// Pre-create a READY-TO-START manager for EVERY protocol of `connection` so
    /// the widget can switch to any of them by start (no reconfigure, no
    /// "connect it once in-app first"). PTP: one disabled NETunnelProviderManager
    /// each; IPSec: the shared NEVPNManager slot loaded (disabled) with this
    /// connection's profile. Skips the `activeProtocol` (connect() already
    /// configured + started it). Best-effort; runs detached after connect.
    /// Not on the Mac: it has no widget.
    func prepareSwitchManagers(_ connection: SavedConnection, activeProtocol: VpnProtocol) async {
        #if !os(macOS)
        let mgrs = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
        var seen = Set<VpnProtocol>()
        for cfg in connection.protocols where seen.insert(cfg.protocol).inserted {
            if Task.isCancelled { return }
            if cfg.protocol == activeProtocol { continue }
            if cfg.protocol == .ipsec {
                guard let profile = try? SswanProfile.parse(cfg.configContent),
                      let proto = try? makeIKEv2Proto(profile) else { continue }
                let ike = NEVPNManager.shared()
                try? await ike.loadFromPreferences()
                // Don't clobber a live IPSec session (another connection); only
                // pre-load the slot when it's idle.
                let st = ike.connection.status
                if st == .connected || st == .connecting || st == .reasserting { continue }
                proto.serverAddress = profile.remote.addr
                ike.protocolConfiguration = proto
                ike.localizedDescription = connection.name
                ike.isOnDemandEnabled = false
                ike.isEnabled = false
                try? await ike.saveToPreferences()
            } else {
                let name = TunnelProviderConfig.ptpManagerName(
                    connectionName: connection.name, protocolRaw: cfg.protocol.rawValue)
                let m = mgrs.first { $0.localizedDescription == name } ?? NETunnelProviderManager()
                let p = NETunnelProviderProtocol()
                p.providerBundleIdentifier = TunnelProviderConfig.bundleIdentifier
                p.serverAddress = cfg.serverAddress
                p.providerConfiguration = TunnelProviderConfig.make(
                    protocolRaw: cfg.protocol.rawValue, configContent: cfg.configContent,
                    connectionId: connection.id, configId: cfg.id,
                    dnsOverride: dnsOverride, killSwitch: killSwitch,
                    mtuOverride: resolvedMTU(for: cfg.protocol),
                    loginNotice: loginNotice(connection, cfg))
                applyKillSwitch(p)
                m.protocolConfiguration = p
                m.localizedDescription = name
                m.isOnDemandEnabled = false
                m.isEnabled = false   // ready, not active
                try? await m.saveToPreferences()
            }
        }
        #endif
    }

    /// The MTU to pin for one protocol on this connect, or 0 for
    /// "leave the config alone".
    ///
    /// IPSec is excluded on purpose, and not because we have not got
    /// round to it: IKEv2 runs through `NEVPNProtocolIKEv2`, a
    /// system-managed tunnel with no packet-tunnel provider, so there
    /// is no MTU surface to write to. The UI disables the field to
    /// match — see `MtuOverride.isSupported`.
    private func resolvedMTU(for proto: VpnProtocol) -> Int {
        guard MtuOverride.isSupported(proto.rawValue) else { return 0 }
        return MtuOverride.resolve(protocolKey: proto.rawValue, global: mtuOverride)
    }

    private func refreshStatus() {
        // Derive status from the ACTUAL system state, regardless of who
        // started the tunnel (manual connect OR iOS on-demand). Find a live
        // PTP manager; else fall back to the IKEv2 personal-VPN session.
        let livePTP = managers.first { m in
            switch m.connection.status {
            case .connected, .connecting, .reasserting: return true
            default: return false
            }
        }
        let ikeStatus = NEVPNManager.shared().connection.status
        let ikeLive = ikeStatus == .connected || ikeStatus == .connecting || ikeStatus == .reasserting
        // Prefer the IKEv2 personal-VPN status when IPSec is the active protocol
        // (its connection is the single NEVPNManager.shared() slot the injector
        // owns). Without this, a stale/connecting PTP manager MASKS a live IPSec
        // → the app thinks nothing is up → tears it down + fails over to
        // WireGuard (the reported "app doesn't recognise the personal VPN" bug).
        if activeProtocol == .ipsec, ikeLive {
            buildIKEv2Status()
        } else if let m = livePTP {
            buildPTPStatus(from: m)
        } else if ikeLive {
            buildIKEv2Status()
        } else {
            self.status = .disconnected
        }
        // Keep the throughput poller alive whenever the tunnel is UP — including
        // tunnels iOS brought up via on-demand AFTER a manual disconnect, which
        // never go through connect()/startPolling(). This observer fires on
        // NEVPNStatusDidChange, so a reconnect we didn't start (re)starts the
        // poller here; otherwise rx/tx froze until the app was killed+relaunched.
        // Stop it when down so we don't poll an idle tunnel. Cheap + leak-free
        // (reads cached managers + the App Group stats store; no preference
        // reload). The poller calls refreshStatus itself, but the pollTask==nil
        // guard prevents re-spawning each tick.
        if self.status.connected {
            if pollTask == nil { startPolling() }
        } else if pollTask != nil {
            pollTask?.cancel()
            pollTask = nil
        }
        for (_, c) in statusContinuations {
            c.yield(self.status)
        }
    }

    /// PTP protocols (WG / AWG / OVPN): connected-state + identity from the
    /// live NETunnelProviderManager (works for app-started AND iOS on-demand
    /// tunnels); rx/tx + endpoint + handshake from the App Group store the
    /// extension writes.
    private func buildPTPStatus(from m: NETunnelProviderManager) {
        let connected = m.connection.status == .connected
        let pc = (m.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        // The manager is named "<connection> · <Protocol>" (per-protocol) — strip
        // the protocol suffix for the display name (robust even when the tunnel
        // was started by iOS on-demand and activeConnectionName isn't set yet).
        let rawName = m.localizedDescription ?? activeConnectionName
        let connName = rawName.range(of: " · ", options: .backwards)
            .map { String(rawName[..<$0.lowerBound]) } ?? rawName
        let connID = (pc?["connection_id"] as? String) ?? activeConnectionID
        let proto = VpnProtocol(rawValue: (pc?["protocol"] as? String) ?? "") ?? activeProtocol
        let snap = TunnelStatsStore.read()
        let uptime: Int64
        if let at = snap?.connectedAtEpoch, at > 0, connected {
            uptime = max(0, Int64(Date().timeIntervalSince1970) - at)
        } else {
            uptime = 0
        }
        self.status = VpnStatus(
            connected: connected,
            connectionName: connName,
            connectionID: connID,
            activeProtocol: proto,
            uptime: uptime,
            rxBytes: snap?.rxBytes ?? 0,
            txBytes: snap?.txBytes ?? 0,
            localAddress: snap?.localAddress ?? "",
            serverEndpoint: snap?.serverEndpoint ?? "",
            lastHandshake: Self.formatHandshakeAge(snap?.lastHandshakeEpoch ?? 0),
            error: snap?.lastError ?? "",
            countersAtEpochMs: snap?.updatedAtEpochMs ?? 0
        )
    }

    /// Format a last-handshake epoch as a human "x ago" string (WG/AWG
    /// only; "" when unknown). Mirrors Android's lastHandshake display.
    static func formatHandshakeAge(_ epoch: Int64) -> String {
        guard epoch > 0 else { return "" }
        let age = Int64(Date().timeIntervalSince1970) - epoch
        if age < 0 { return loc("just now") }
        if age < 2 { return loc("1 second ago") }
        if age < 60 { return loc("\(age) seconds ago") }
        if age < 120 { return loc("1 minute ago") }
        if age < 3600 { return loc("\(age / 60) minutes ago") }
        if age < 7200 { return loc("1 hour ago") }
        return loc("\(age / 3600) hours ago")
    }

    /// From the profile in the system, so it is also known when iOS started the
    /// tunnel or the app was restarted.
    private static func ipsecEndpoint() -> String {
        guard let proto = NEVPNManager.shared().protocolConfiguration as? NEVPNProtocolIKEv2 else { return "" }
        return EndpointName.ipsec(address: proto.serverAddress ?? "", identity: proto.remoteIdentifier)
    }

    /// IKEv2 Personal VPN: connected-state from NEVPNConnection. No
    /// public byte counters on iOS, so rx/tx remain 0.
    private func buildIKEv2Status() {
        let connection = NEVPNManager.shared().connection
        let connected = connection.status == .connected
        let uptime: Int64
        if connected, let since = connection.connectedDate {
            uptime = max(0, Int64(Date().timeIntervalSince(since)))
        } else {
            uptime = 0
        }

        // Traffic: IKEv2 has no NE byte API, so read the tunnel interface's
        // 64-bit kernel counters (sysctl NET_RT_IFLIST2 / if_data64). The IKEv2
        // Personal VPN uses `ipsec0` (not a utun); identify it as the interface
        // that appeared since the pre-connect snapshot, capture a baseline, then
        // report current-minus-baseline.
        var rx: Int64 = 0, tx: Int64 = 0
        if connected {
            // New IKE session (connectedDate advanced) → fresh tunnel; drop the
            // per-interface baselines so growth is measured from this session.
            // This is the path-independent re-arm for an IPSec→IPSec switch (which
            // doesn't always run connectViaIKEv2's reset).
            if let since = connection.connectedDate, since != ipsecSessionDate {
                ipsecSessionDate = since
                ipsecIfaceBase.removeAll()
                ipsecTrafficLogged = false
            }
            // Sum the GROWTH of every live ipsec* interface since the session
            // started. We don't assume which one carries the tunnel (a switch
            // moves ipsec0→ipsec1 with the old lingering): each gets a first-sight
            // baseline, so the dying interface contributes ~0 and the live one the
            // real session bytes.
            var diag: [String] = []
            for ifn in Self.utunNames().filter({ $0.hasPrefix("ipsec") }).sorted() {
                guard let c = Self.interfaceByteCounts(ifn) else { continue }
                let base = ipsecIfaceBase[ifn] ?? c
                if ipsecIfaceBase[ifn] == nil { ipsecIfaceBase[ifn] = c }
                rx += max(0, c.rx - base.rx)
                tx += max(0, c.tx - base.tx)
                diag.append("\(ifn):rx=\(c.rx),tx=\(c.tx)")
            }
            // One-time diagnostic: absolute bytes of every ipsec* interface so a
            // device log shows which one actually accounts traffic if rx/tx stay 0.
            if !ipsecTrafficLogged {
                ipsecTrafficLogged = true
                PrivycsLog.log("IPSec traffic: ifaces=[\(diag.joined(separator: " "))] -> session rx=\(rx) tx=\(tx)")
            }
        } else {
            ipsecIfaceBase.removeAll()
            ipsecSessionDate = nil
        }

        // Connect-screen detail rows: the assigned VPN IP read live off the
        // ipsec* interface, and the server from the saved profile. (IKEv2
        // has no "last handshake" concept, so that row stays empty for IPSec.)
        let localAddr = connected ? Self.ipsecLocalAddress() : ""
        self.status = VpnStatus(
            connected: connected,
            connectionName: activeConnectionName,
            connectionID: activeConnectionID,
            activeProtocol: activeProtocol ?? .ipsec,
            uptime: uptime,
            rxBytes: rx,
            txBytes: tx,
            localAddress: localAddr,
            serverEndpoint: connected ? Self.ipsecEndpoint() : "",
            countersAtEpochMs: Int64(Date().timeIntervalSince1970 * 1000)
        )
    }

    // MARK: - utun byte counters (IKEv2 traffic)

    /// Current VPN tunnel interface names. Apple's IKEv2 *Personal VPN*
    /// (NEVPNManager) brings up an `ipsec0` interface — NOT a `utun` (those are
    /// for packet-tunnel providers like WireGuard). A device log proved the
    /// connect added no new utun (`iface=none`), so we must watch `ipsec*` too;
    /// the snapshot-diff then finds `ipsec0` as the freshly-appeared interface.
    private static func utunNames() -> Set<String> {
        var names = Set<String>()
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let start = head else { return names }
        defer { freeifaddrs(head) }
        var cur: UnsafeMutablePointer<ifaddrs>? = start
        while let p = cur {
            let n = String(cString: p.pointee.ifa_name)
            if n.hasPrefix("utun") || n.hasPrefix("ipsec") {
                names.insert(n)
            }
            cur = p.pointee.ifa_next
        }
        return names
    }

    /// Assigned inner IP(s) on the live `ipsec*` interface(s) — the IKEv2
    /// tunnel's VPN IP, for the Connect-screen "VPN IP" row (NEVPNConnection
    /// exposes no inner-address accessor). Skips link-local/loopback; strips the
    /// `%scope` suffix; comma-joins v4 + v6.
    private static func ipsecLocalAddress() -> String {
        var parts: [String] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let start = head else { return "" }
        defer { freeifaddrs(head) }
        var cur: UnsafeMutablePointer<ifaddrs>? = start
        while let p = cur {
            defer { cur = p.pointee.ifa_next }
            guard String(cString: p.pointee.ifa_name).hasPrefix("ipsec"),
                  let sa = p.pointee.ifa_addr else { continue }
            let fam = sa.pointee.sa_family
            guard fam == UInt8(AF_INET) || fam == UInt8(AF_INET6) else { continue }
            let salen = socklen_t(fam == UInt8(AF_INET)
                ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, salen, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let ip = String(cString: host).split(separator: "%").first.map(String.init) ?? ""
            if ip.isEmpty || ip == "::1" || ip.hasPrefix("127.") || ip.lowercased().hasPrefix("fe80") { continue }
            // Only the ASSIGNED VPN inner address. The IKEv2 ipsec* interface can
            // also carry PUBLIC (GUA) IPv6 that is NOT the VPN IP — the user saw
            // those wrongly shown as "VPN IP". Keep IPv4 + ULA (fc00::/7) v6, drop
            // global v6. (Privycs IPSec assigns a private v4 inner address.)
            if ip.contains(":") {
                let l = ip.lowercased()
                if !(l.hasPrefix("fc") || l.hasPrefix("fd")) { continue }
            }
            if !parts.contains(ip) { parts.append(ip) }
        }
        return parts.joined(separator: ", ")
    }

    /// 64-bit kernel rx/tx byte counters for an interface via
    /// sysctl(NET_RT_IFLIST2) → if_msghdr2.if_data64 (ifi_ibytes/ifi_obytes are
    /// u_int64_t). Avoids the 32-bit getifaddrs if_data wrap at 4 GB. nil if
    /// not found.
    private static func interfaceByteCounts(_ ifname: String) -> (rx: Int64, tx: Int64)? {
        var mib: [Int32] = [CTL_NET, AF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len = 0
        guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: len)
        let ok = buf.withUnsafeMutableBytes { sysctl(&mib, 6, $0.baseAddress, &len, nil, 0) == 0 }
        guard ok else { return nil }
        return buf.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> (Int64, Int64)? in
            guard let base = raw.baseAddress else { return nil }
            var off = 0
            while off + MemoryLayout<if_msghdr>.size <= len {
                let hdr = base.advanced(by: off).assumingMemoryBound(to: if_msghdr.self)
                let msglen = Int(hdr.pointee.ifm_msglen)
                if msglen <= 0 { break }
                // RTM_IFINFO2 == 0x12 (from <net/route.h>); the constant isn't
                // surfaced in the Swift Darwin module on this SDK, so use the
                // literal. if_msghdr2/if_data64 ARE available.
                if hdr.pointee.ifm_type == UInt8(0x12) {
                    let m2 = base.advanced(by: off).assumingMemoryBound(to: if_msghdr2.self)
                    var nameBuf = [CChar](repeating: 0, count: Int(IFNAMSIZ))
                    if if_indextoname(UInt32(m2.pointee.ifm_index), &nameBuf) != nil,
                       String(cString: nameBuf) == ifname {
                        let d = m2.pointee.ifm_data
                        return (Int64(bitPattern: d.ifi_ibytes), Int64(bitPattern: d.ifi_obytes))
                    }
                }
                off += msglen
            }
            return nil
        }
    }
}

enum VPNError: LocalizedError {
    case noConfig
    case tunnelDidNotEstablish(VpnProtocol)
    /// The profile requires an RFC 8784 PPK but this OS has no
    /// `NEVPNProtocolIKEv2.ppkConfiguration` (pre iOS 18 / macOS 15).
    case ppkRequiresNewerOS
    var errorDescription: String? {
        switch self {
        case .noConfig: return loc("No protocol config selected")
        case .tunnelDidNotEstablish(let p):
            return loc("\(p.displayName) tunnel did not establish")
        case .ppkRequiresNewerOS:
            #if os(macOS)
            return loc("This interface requires post-quantum protection (PPK), which needs macOS 15 or newer.")
            #else
            return loc("This interface requires post-quantum protection (PPK), which needs iOS 18 or newer.")
            #endif
        }
    }
}
