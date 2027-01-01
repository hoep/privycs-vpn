import NetworkExtension
import PrivycsCore
#if os(iOS)
import WidgetKit   // not available to the tvOS tunnel target
#endif
#if canImport(OpenVPNCore)
import UserNotifications
#endif
import os

/// Apple Network Extension PacketTunnelProvider. Eines davon pro
/// Tunnel-Lifetime — wird vom System gestartet (cold-start),
/// stoppt sich selbst bei `cancelTunnel(...)`, hat ~10MB Memory-
/// Limit und KEIN UI-Access. Status-Communication zur Main-App
/// über `NWTCPConnection`-style IPC oder UserDefaults (App Group).
///
/// Diese Klasse dispatched zu protocol-spezifischen Bridges
/// (WireGuardBridge, AmneziaWGBridge, OpenVPNBridge). IPSec läuft
/// NICHT durch den PTP — der nutzt NEVPNManager mit
/// NEIKEv2VPNConfiguration aus der Main-App direkt.
public final class PrivycsPacketTunnelProvider: NEPacketTunnelProvider {

    /// Aktuell aktive Bridge (eine pro Tunnel-Lifetime).
    private var activeBridge: (any TunnelProtocolBridge)?

    /// Logger via os_log — landet im macOS/iOS Console.app unter
    /// subsystem com.privycs.vpn.tunnel.
    private let logger = Logger(subsystem: "com.privycs.vpn.tunnel", category: "PTP")

    /// Periodic stats reporter — publishes rx/tx + endpoint to the
    /// App Group store so the main app's Connect screen can render
    /// live throughput. Cancelled on stop.
    private var statsTask: Task<Void, Never>?
    private var protocolRaw: String = ""
    private var connectedAtEpoch: Int64 = 0

    // MARK: — NEPacketTunnelProvider override

    /// WireGuardKit and the OpenVPNBridge call this to apply the tunnel's
    /// network settings. We override ONLY to log the EXACT IPv4/IPv6
    /// interface addresses + IPv6 included routes the OS actually receives.
    /// The adapter's own log prints route COUNTS but not the v6 SOURCE
    /// address — the missing datum for diagnosing "AmneziaWG has no IPv6"
    /// (a tunnel with a v6 route but no v6 source address can't originate v6).
    public override func setTunnelNetworkSettings(_ tunnelNetworkSettings: NETunnelNetworkSettings?,
                                                  completionHandler: ((Error?) -> Void)? = nil) {
        if let s = tunnelNetworkSettings as? NEPacketTunnelNetworkSettings {
            let v4 = s.ipv4Settings?.addresses ?? []
            let v6 = s.ipv6Settings?.addresses ?? []
            let v6routes = (s.ipv6Settings?.includedRoutes ?? [])
                .map { "\($0.destinationAddress)/\($0.destinationNetworkPrefixLength)" }
            PrivycsLog.log("PTP applied settings — v4-addr=\(v4) v6-addr=\(v6) v6-inc-routes=\(v6routes) dns=\(s.dnsSettings?.servers ?? [])")
        }
        super.setTunnelNetworkSettings(tunnelNetworkSettings, completionHandler: completionHandler)
    }

    public override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        logger.info("PacketTunnelProvider startTunnel")
        // Tunnel-Config kommt von der Main-App via
        // protocolConfiguration.providerConfiguration (set when
        // installing the NEVPNManager configuration). Erwartet
        // mind. den protocol-string + connection/pool-id.
        guard let providerConfig = (self.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration,
              let protocolRaw = providerConfig["protocol"] as? String,
              let proto = VpnProtocol(rawValue: protocolRaw) else {
            logger.error("PTP: missing or invalid 'protocol' in providerConfiguration")
            completionHandler(TunnelError.missingProviderConfig)
            return
        }

        // Dispatch zur richtigen Bridge.
        let bridge: any TunnelProtocolBridge
        switch proto {
        case .wireguard:
            bridge = WireGuardBridge(provider: self)
        case .amneziawg:
            bridge = AmneziaWGBridge(provider: self)
        case .openvpn:
            // Only the iOS and macOS tunnels link OpenVPNCore; elsewhere
            // this branch and the bridge compile out.
#if canImport(OpenVPNCore)
            bridge = OpenVPNBridge(provider: self) { [weak self] in self?.connectionLost($0) }
#else
            logger.error("PTP: OpenVPN is not supported on this platform (tvOS)")
            completionHandler(TunnelError.unsupportedProtocol(proto))
            return
#endif
        case .ipsec:
            // Sollte hier nie ankommen — IPSec geht via NEVPNManager
            // direkt, NICHT durch PTP. Defensive log + reject.
            logger.error("PTP: IPSec routes via NEVPNManager, not PTP")
            completionHandler(TunnelError.unsupportedProtocol(proto))
            return
        }
        activeBridge = bridge
        self.protocolRaw = proto.rawValue

        Task {
            do {
                var config = providerConfig
                #if canImport(OpenVPNCore)
                if proto == .openvpn {
                    config = try Self.withLogin(await Self.withValidCertificate(providerConfig), options: options)
                }
                #endif
                try await bridge.start(providerConfig: config)
                self.connectedAtEpoch = Int64(Date().timeIntervalSince1970)
                self.startStatsReporting()
                PrivycsLog.log("tunnel up — \(proto.rawValue)")
                completionHandler(nil)
            } catch {
                self.logger.error("PTP: bridge.start failed: \(error.localizedDescription)")
                PrivycsLog.log("tunnel start failed (\(proto.rawValue)): \(error.localizedDescription)")
                TunnelStatsStore.write(TunnelStatsSnapshot(
                    connected: false, protocolRaw: self.protocolRaw,
                    lastError: error.localizedDescription))
                completionHandler(error)
            }
        }
    }

    /// On-demand starts this without the app. Use a certificate renewed since
    /// the system profile was saved, and say so when it has ended: the server
    /// refuses it without an answer, which would look like a timeout.
    private static func withValidCertificate(_ providerConfig: [String: Any]) async throws -> [String: Any] {
        guard let system = providerConfig["config_content"] as? String,
              let connectionID = providerConfig["connection_id"] as? String,
              let configID = providerConfig["config_id"] as? String else { return providerConfig }
        // Not readable while the device is locked; then the system's copy has to do.
        let stored = try? await ConnectionRepository().configContent(connectionID: connectionID, configID: configID)
        var content = CertProfile.newest(.openvpn, system: system, stored: stored)
        // The login may have been changed since, too.
        if let login = stored.map({ OvpnCredentials.split($0).auth }), !login.user.isEmpty {
            content = OvpnCredentials.with(content, user: login.user, pass: login.pass)
        }
        if let end = CertProfile.expiredSince(.openvpn, content) {
            throw TunnelError.nativeFault(CertProfile.expiredError(end))
        }
        var config = providerConfig
        config["config_content"] = content
        return config
    }

    #if canImport(OpenVPNCore)
    /// Takes the login out of the profile and hands it over separately. The
    /// app passes it when it starts the tunnel; on-demand and the widget do
    /// not, and depend on a saved one.
    private static func withLogin(_ providerConfig: [String: Any], options: [String: NSObject]?) throws -> [String: Any] {
        let (bare, auth) = OvpnCredentials.split(providerConfig["config_content"] as? String ?? "")
        guard auth.needed else { return providerConfig }
        let connectionID = providerConfig["connection_id"] as? String ?? ""
        let configID = providerConfig["config_id"] as? String ?? ""
        let key = OvpnLoginState.key(connectionID: connectionID, configID: configID)
        let given = options?["ovpn_user"] as? String
        let user = given ?? auth.user
        if user.isEmpty || (given == nil && OvpnLoginState.isRefused(key)) {
            if OvpnLoginState.shouldNotify(key) { notify(providerConfig["login_notice"] as? String) }
            throw TunnelError.nativeFault(OvpnCredentials.errorText(
                .init(rejected: !user.isEmpty, connectionID: connectionID, configID: configID)))
        }
        var config = providerConfig
        config["config_content"] = bare
        config["ovpn_user"] = user
        config["ovpn_pass"] = given == nil ? auth.pass : (options?["ovpn_pass"] as? String ?? "")
        return config
    }

    private static func notify(_ text: String?) {
        guard let text, !text.isEmpty else { return }
        let content = UNMutableNotificationContent()
        content.title = "Privycs VPN"
        content.body = text
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "ovpn-login", content: content, trigger: nil))
    }
    #endif

    /// The server has ended the connection for good. Ends the tunnel too, or
    /// the system would go on showing one that carries nothing.
    private func connectionLost(_ error: Error) {
        logger.error("PTP: connection lost: \(error.localizedDescription)")
        PrivycsLog.log("tunnel lost — \(error.localizedDescription)")
        statsTask?.cancel()
        statsTask = nil
        TunnelStatsStore.write(TunnelStatsSnapshot(
            connected: false, protocolRaw: protocolRaw, lastError: error.localizedDescription))
        cancelTunnelWithError(error)
    }

    /// 1s loop publishing the bridge's live stats to the App Group.
    private func startStatsReporting() {
        statsTask?.cancel()
        statsTask = Task { [weak self] in
            var tick = 0
            var prevRx: Int64 = 0, prevTx: Int64 = 0
            var prevAt: Date?
            var rxHist: [Double] = [], txHist: [Double] = []
            while !Task.isCancelled {
                guard let self, let bridge = self.activeBridge else { break }
                let s = await bridge.currentStats()
                let now = Date()

                // Divide by the MEASURED interval, not by an assumed 1 second. The
                // loop period is 1s PLUS however long currentStats() and the App
                // Group write take, so it is always over a second and stretches
                // further under load — treating the raw byte delta as "per second"
                // reported a throughput that was systematically low and wandered
                // with system load. A counter regression (bridge restart, rekey)
                // clamps to 0 and re-baselines rather than emitting a spike.
                var rxSpeed: Int64 = 0
                var txSpeed: Int64 = 0
                if let last = prevAt {
                    let dt = now.timeIntervalSince(last)
                    if dt > 0.1 {
                        rxSpeed = Int64(max(0, Double(s.rx - prevRx) / dt))
                        txSpeed = Int64(max(0, Double(s.tx - prevTx) / dt))
                    }
                }
                prevRx = s.rx; prevTx = s.tx; prevAt = now
                rxHist.append(Double(rxSpeed)); txHist.append(Double(txSpeed))
                if rxHist.count > 30 { rxHist.removeFirst(rxHist.count - 30) }
                if txHist.count > 30 { txHist.removeFirst(txHist.count - 30) }
                TunnelStatsStore.write(TunnelStatsSnapshot(
                    connected: true,
                    rxBytes: s.rx,
                    txBytes: s.tx,
                    localAddress: s.localAddress,
                    serverEndpoint: s.serverEndpoint,
                    protocolRaw: self.protocolRaw,
                    connectedAtEpoch: self.connectedAtEpoch,
                    lastHandshakeEpoch: s.lastHandshakeEpoch,
                    rxSpeed: rxSpeed,
                    txSpeed: txSpeed,
                    rxHistory: rxHist,
                    txHistory: txHist,
                    updatedAtEpochMs: Int64(now.timeIntervalSince1970 * 1000)
                ))
                // Nudge the home-screen widget to re-read the fresh counters every
                // ~30s. iOS throttles widget refreshes (a closed-app widget can't
                // update per-second — OS budget), so this is best-effort.
                tick += 1
                #if os(iOS)
                if tick % 30 == 0 { WidgetCenter.shared.reloadAllTimelines() }
                #endif
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    public override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        logger.info("PTP stopTunnel reason=\(reason.rawValue)")
        PrivycsLog.log("tunnel down — reason \(reason.rawValue)")
        statsTask?.cancel()
        statsTask = nil
        TunnelStatsStore.clear()
        Task {
            await activeBridge?.stop(reason: reason)
            activeBridge = nil
            completionHandler()
        }
    }

    public override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)? = nil) {
        // Main-App ↔ PTP IPC channel. Erwartet JSON {"cmd": "..."}
        // mit befehlen wie "stats", "ping". Phase 2: nur stub.
        let response = "{\"ok\":true}".data(using: .utf8)
        completionHandler?(response)
    }
}

// MARK: — Protocol-Bridge interface

/// Einheitliches Interface das alle protokoll-spezifischen Bridges
/// implementieren. Async/await — die ist NE-Framework-freundlich
/// weil PTP's completionHandler-Pattern via Task wrapped wird.
public protocol TunnelProtocolBridge: AnyObject, Sendable {
    func start(providerConfig: [String: Any]) async throws
    func stop(reason: NEProviderStopReason) async
    /// Live throughput + tunnel info for the App-Group stats channel.
    /// Default returns zeros; bridges override where the backend
    /// exposes counters.
    func currentStats() async -> BridgeStats
}

public extension TunnelProtocolBridge {
    func currentStats() async -> BridgeStats { BridgeStats() }
}

/// Per-poll stats contribution from a bridge.
public struct BridgeStats: Sendable {
    public var rx: Int64
    public var tx: Int64
    public var localAddress: String
    public var serverEndpoint: String
    /// UNIX epoch (seconds) of the last successful WireGuard/AmneziaWG
    /// handshake. 0 = none yet / protocol without handshake tracking.
    public var lastHandshakeEpoch: Int64
    public init(rx: Int64 = 0, tx: Int64 = 0, localAddress: String = "",
                serverEndpoint: String = "", lastHandshakeEpoch: Int64 = 0) {
        self.rx = rx
        self.tx = tx
        self.localAddress = localAddress
        self.serverEndpoint = serverEndpoint
        self.lastHandshakeEpoch = lastHandshakeEpoch
    }
}

public enum TunnelError: LocalizedError {
    case missingProviderConfig
    case unsupportedProtocol(VpnProtocol)
    case bridgeNotImplemented(VpnProtocol)
    case nativeFault(String)

    public var errorDescription: String? {
        switch self {
        case .missingProviderConfig:
            return "providerConfiguration is missing required keys"
        case .unsupportedProtocol(let p):
            return "Protocol \(p.rawValue) is not supported by the packet-tunnel provider"
        case .bridgeNotImplemented(let p):
            return "Bridge for protocol \(p.rawValue) is not yet implemented"
        case .nativeFault(let msg):
            return "Native tunnel fault: \(msg)"
        }
    }
}
