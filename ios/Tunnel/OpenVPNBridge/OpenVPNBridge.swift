import Foundation
import NetworkExtension
import PrivycsCore
import os

// Only the iOS and macOS tunnel targets link OpenVPNCore. On tvOS this whole
// file compiles out, like the `.openvpn` dispatch in PacketTunnelProvider.
#if canImport(OpenVPNCore)
import Network

/// OpenVPN packet tunnel bridge on the OpenVPN 3 core (MPL-2.0, see
/// ThirdParty/OpenVPNCore). Vor dem Übergeben an OVPN3 läuft der
/// Config-Inhalt durch `OVPNCompatPreprocessor` — strippt unsupported
/// directives, normalisiert Legacy-Syntax.
public final class OpenVPNBridge: TunnelProtocolBridge, @unchecked Sendable {
    private unowned let provider: NEPacketTunnelProvider
    private let logger = Logger(subsystem: "com.privycs.vpn.tunnel", category: "OVPNBridge")
    private var connectContinuation: CheckedContinuation<Void, Error>?
    /// Serialises continuation access across the client's callbacks and the
    /// timeout watchdog (this type is `@unchecked Sendable`).
    private let contLock = NSLock()

    private var client: OpenVPNClient?
    private var killSwitch = true
    /// Told when the connection ends for good after it was up.
    private let onLost: (Error) -> Void

    private let monitorQueue = DispatchQueue(label: "com.privycs.vpn.tunnel.ovpn-path")
    private var monitor: NWPathMonitor?
    /// The network the connection runs over; only used on `monitorQueue`.
    private var network: String?
    private var offline = false

    /// Captured from the tunnel network settings at connect, so
    /// currentStats() can surface them on the Connect screen (server endpoint +
    /// assigned VPN IP) like the WG/AWG bridges do. Written on the client's
    /// thread and read by the statistics, so guarded by `contLock`.
    private var localAddress = ""
    private var serverEndpoint = ""

    /// User-pinned tunnel MTU for this connect, or 0 for "inherit".
    ///
    /// Applied in two places on purpose. The `tun-mtu` directive goes
    /// into the config so OpenVPN3 itself knows the size it may build
    /// packets up to; `settings.mtu` is then forced in `apply` below,
    /// which is the one the OS actually acts on.
    private var mtuOverride = 0

    /// Was up, and its end has not been reported yet; guarded by `contLock`.
    private var established = false

    /// Set when the profile logs in with a user name and password.
    private var login: (connectionID: String, configID: String)?

    /// Seconds to wait for a terminal connect event before failing the start.
    /// Without this the CheckedContinuation only resumes on connected /
    /// disconnected / error — if OpenVPN3 never emits any of those (e.g. it
    /// silently stalls in IKE/TLS negotiation) the extension wedges forever.
    private let connectTimeout: TimeInterval = 20

    /// Resume the connect continuation exactly once. The client's callbacks and
    /// the timeout watchdog can race; whoever wins resumes, the rest no-op.
    /// False if the start was over already.
    @discardableResult
    private func resumeConnect(_ result: Result<Void, Error>) -> Bool {
        contLock.lock()
        let cont = connectContinuation
        connectContinuation = nil
        contLock.unlock()
        guard let cont else { return false }
        cont.resume(with: result)
        return true
    }

    public init(provider: NEPacketTunnelProvider, onLost: @escaping (Error) -> Void) {
        self.provider = provider
        self.onLost = onLost
    }

    public func start(providerConfig: [String: Any]) async throws {
        guard let rawIn = providerConfig["config_content"] as? String, !rawIn.isEmpty else {
            throw TunnelError.missingProviderConfig
        }
        // IPv6 leak killswitch — append `route-ipv6 ::/0` + `redirect-gateway
        // ipv6` so v6 routes into the tunnel. Gated by the user's Kill Switch
        // setting (default ON if absent).
        killSwitch = providerConfig["killSwitch"] as? Bool ?? true
        var raw: String
        if killSwitch {
            let v6 = IPv6KillswitchInjector.inject(rawIn, protocol: .openvpn)
            if v6.applied { PrivycsLog.log("OVPN: ipv6-killswitch appended route-ipv6 ::/0") }
            raw = v6.patched
        } else {
            PrivycsLog.log("OVPN: ipv6-killswitch disabled (kill switch off)")
            raw = rawIn
        }
        // DNS override (3-tier resolved by the app, passed in providerConfig) —
        // Android applies it for ALL protocols; iOS previously did WG/AWG only.
        // Drop any server-pushed DNS and inject ours so the override wins
        // (override semantics, matching Android's setDNS on the OVPN profile).
        if let dns = providerConfig["dns_override"] as? String,
           !dns.trimmingCharacters(in: .whitespaces).isEmpty {
            let servers = dns.split(whereSeparator: { $0 == "," || $0 == " " })
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if !servers.isEmpty {
                // Newer servers push `dns server …`, which would win over ours.
                var lines = ["pull-filter ignore \"dhcp-option DNS\"", "pull-filter ignore \"dns server\""]
                lines += servers.map { "dhcp-option DNS \($0)" }
                raw += "\n" + lines.joined(separator: "\n") + "\n"
                PrivycsLog.log("OVPN: DNS override applied (\(servers.joined(separator: ", ")))")
            }
        }
        // Per-protocol MTU override. MtuOverride.patchOpenVPN strips any
        // tun-mtu/link-mtu the profile carries (OpenVPN takes the LAST
        // occurrence, so appending alone would lose), adds a
        // pull-filter so a server-pushed tun-mtu cannot win, and pins
        // ours. Runs BEFORE the compat preprocessor so the preprocessor
        // sees the final directive set.
        if let rawMTU = providerConfig["mtu_override"] as? Int, MtuOverride.isValid(rawMTU) {
            mtuOverride = rawMTU
            raw = MtuOverride.patchOpenVPN(raw, mtu: rawMTU)
            PrivycsLog.log("OVPN: MTU override applied (tun-mtu \(rawMTU))")
        }

        let preprocessed = OVPNCompatPreprocessor().preprocess(raw)
        if !preprocessed.warnings.isEmpty {
            for w in preprocessed.warnings {
                logger.warning("OVPN compat warning: \(String(describing: w), privacy: .public)")
            }
        }

        PrivycsLog.log("OVPN: \(OpenVPNClient.version)")
        let client = OpenVPNClient(flow: provider.packetFlow)
        client.onLog = { [logger] in logger.debug("OVPN log: \($0, privacy: .public)") }
        client.onEvent = { [weak self] in self?.handle($0) }
        client.onConfigure = { [weak self] in self?.apply($0) ?? false }
        client.onFinished = { [weak self] in self?.finished($0) }

        let user = providerConfig["ovpn_user"] as? String
        if user != nil {
            login = (providerConfig["connection_id"] as? String ?? "", providerConfig["config_id"] as? String ?? "")
        }

        // Watchdog: if no terminal event (connected / disconnected / error)
        // arrives within `connectTimeout`, fail the start so the extension can
        // report failure instead of wedging forever. Fires through the same
        // single-resume path as the delegate callbacks (whoever wins, wins).
        let watchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((self?.connectTimeout ?? 20) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.logger.error("OVPN connect timed out — no terminal event")
            self?.resumeConnect(.failure(TunnelError.nativeFault("OpenVPN connect timed out")))
        }
        defer { watchdog.cancel() }

        // Wait for the connected event. The bridge resumes the continuation there
        // OR throws on a fatal error / an early end / the timeout above.
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                contLock.lock()
                connectContinuation = cont
                self.client = client
                contLock.unlock()
                do {
                    try client.start(
                        profile: preprocessed.cleanedConfig,
                        login: user.map { ($0, providerConfig["ovpn_pass"] as? String ?? "") },
                        // Without a certificate the core would ask us for one.
                        hasClientCert: user == nil || OvpnCredentials.hasClientCert(raw),
                        appVersion: "PrivycsVPN \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                } catch {
                    resumeConnect(.failure(TunnelError.nativeFault("OpenVPN config apply: \(error.localizedDescription)")))
                }
            }
        } catch {
            await takeClient()?.stop()
            throw error
        }
        watchNetwork()
    }

    public func stop(reason: NEProviderStopReason) async {
        logger.info("OVPN stop reason=\(reason.rawValue)")
        monitor?.cancel()
        monitor = nil
        await takeClient()?.stop()
    }

    private func takeClient() -> OpenVPNClient? {
        contLock.lock()
        defer { contLock.unlock() }
        let taken = client
        client = nil
        return taken
    }

    private var currentClient: OpenVPNClient? {
        contLock.lock()
        defer { contLock.unlock() }
        return client
    }

    /// Live traffic + endpoint/VPN-IP for the Connect screen + widget. rx/tx
    /// count what is exchanged with the server; endpoint + localAddress are
    /// captured when the tunnel settings are applied.
    public func currentStats() async -> BridgeStats {
        let traffic = currentClient?.traffic ?? (received: 0, sent: 0)
        let shown = endpoints
        return BridgeStats(rx: traffic.received, tx: traffic.sent,
                           localAddress: shown.local, serverEndpoint: shown.server)
    }

    private var endpoints: (local: String, server: String) {
        contLock.lock()
        defer { contLock.unlock() }
        return (localAddress, serverEndpoint)
    }

    // MARK: Events

    private func handle(_ event: OpenVPNClient.Event) {
        logger.info("OVPN event=\(event.name, privacy: .public) msg=\(event.info, privacy: .public)")
        if event.isError { PrivycsLog.log("OVPN: \(event.name) \(event.info)") }
        if event.name == "CONNECTED" {
            contLock.lock()
            established = true
            if let name = EndpointName.fromOpenVPN(connected: event.info) { serverEndpoint = name }
            contLock.unlock()
            resumeConnect(.success(()))
        } else if event.isFatal {
            end(with: error(for: event))
        }
    }

    private func error(for event: OpenVPNClient.Event) -> Error {
        if let fault = OpenVPNFault(event: event.name, info: event.info) {
            return TunnelError.nativeFault(fault.errorText)
        }
        if let login, event.name == "AUTH_FAILED" {
            OvpnLoginState.markRefused(OvpnLoginState.key(connectionID: login.connectionID, configID: login.configID))
            return TunnelError.nativeFault(OvpnCredentials.errorText(
                .init(rejected: true, connectionID: login.connectionID, configID: login.configID)))
        }
        return TunnelError.nativeFault("OpenVPN \(event.name) \(event.info)".trimmingCharacters(in: .whitespaces))
    }

    private func finished(_ reason: String?) {
        end(with: TunnelError.nativeFault(reason ?? "OpenVPN disconnected"))
    }

    /// Fails the start, or reports that an established connection is gone for
    /// good. The first reason counts, and none after stop().
    private func end(with error: Error) {
        if resumeConnect(.failure(error)) { return }
        contLock.lock()
        let report = client != nil && established
        established = false
        contLock.unlock()
        if report { onLost(error) }
    }

    // MARK: Network settings

    /// Runs on the client's thread, which waits for the system.
    private func apply(_ network: OpenVPNNetwork) -> Bool {
        let settings = makeSettings(network)
        contLock.lock()
        serverEndpoint = network.remote
        localAddress = network.addresses.map(\.address).joined(separator: ", ")
        contLock.unlock()
        let done = DispatchSemaphore(value: 0)
        var failure: Error?
        provider.setTunnelNetworkSettings(settings) {
            failure = $0
            done.signal()
        }
        guard done.wait(timeout: .now() + connectTimeout) == .success else {
            PrivycsLog.log("OVPN: the system did not apply the network settings")
            return false
        }
        if let failure { PrivycsLog.log("OVPN: network settings refused: \(failure.localizedDescription)") }
        return failure == nil
    }

    private func makeSettings(_ network: OpenVPNNetwork) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: network.remote)
        func route4(_ a: OpenVPNNetwork.Address) -> NEIPv4Route {
            a.prefix == 0 ? .default() : NEIPv4Route(destinationAddress: a.address, subnetMask: a.mask)
        }
        func route6(_ a: OpenVPNNetwork.Address) -> NEIPv6Route {
            a.prefix == 0 ? .default() : NEIPv6Route(destinationAddress: a.address, networkPrefixLength: NSNumber(value: a.prefix))
        }

        let v4 = network.addresses(ipv6: false), v6 = network.addresses(ipv6: true)
        // Without an address, a default route into the tunnel blocks the family.
        let block4 = network.mustBlock(ipv6: false, killSwitch: killSwitch)
        let block6 = network.mustBlock(ipv6: true, killSwitch: killSwitch)
        if !v4.isEmpty || block4 {
            let ip = NEIPv4Settings(addresses: v4.map(\.address), subnetMasks: v4.map(\.mask))
            ip.includedRoutes = block4 ? [.default()] : network.included(ipv6: false).map(route4)
            ip.excludedRoutes = network.excluded(ipv6: false).map(route4)
            settings.ipv4Settings = ip
        }
        if !v6.isEmpty || block6 {
            let ip = NEIPv6Settings(addresses: v6.map(\.address), networkPrefixLengths: v6.map { NSNumber(value: $0.prefix) })
            ip.includedRoutes = block6 ? [.default()] : network.included(ipv6: true).map(route6)
            ip.excludedRoutes = network.excluded(ipv6: true).map(route6)
            settings.ipv6Settings = ip
        }
        if block6 { PrivycsLog.log("OVPN: the server has no IPv6, blocked so that it cannot leak") }

        if !network.dns.isEmpty {
            let dns = NEDNSSettings(servers: network.dns)
            dns.searchDomains = network.searchDomains
            dns.matchDomains = network.matchDomains
            dns.matchDomainsNoSearch = !network.splitDomains.isEmpty
            settings.dnsSettings = dns
        }

        if network.httpProxy != nil || network.httpsProxy != nil || network.proxyConfigURL != nil {
            let proxy = NEProxySettings()
            if let p = network.httpProxy {
                proxy.httpServer = NEProxyServer(address: p.host, port: p.port)
                proxy.httpEnabled = true
            }
            if let p = network.httpsProxy {
                proxy.httpsServer = NEProxyServer(address: p.host, port: p.port)
                proxy.httpsEnabled = true
            }
            if let url = network.proxyConfigURL.flatMap(URL.init(string:)) {
                proxy.proxyAutoConfigurationURL = url
                proxy.autoProxyConfigurationEnabled = true
            }
            proxy.exceptionList = network.proxyBypass
            settings.proxySettings = proxy
        }

        // Force the pinned MTU onto the settings the OS receives: whatever
        // OpenVPN3 negotiated, what the tunnel interface ends up with is what
        // we put here.
        if MtuOverride.isValid(mtuOverride) {
            settings.mtu = NSNumber(value: mtuOverride)
            PrivycsLog.log("OVPN: tunnel MTU forced to \(mtuOverride)")
        } else if network.mtu > 0 {
            settings.mtu = NSNumber(value: network.mtu)
        }
        return settings
    }

    // MARK: Network changes

    /// The sockets of the old network are dead after a change. Without this
    /// the core would notice only when the server has not answered for long.
    private func watchNetwork() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] in self?.networkChanged($0) }
        self.monitor = monitor
        monitor.start(queue: monitorQueue)
    }

    // NetworkExtension has an NWPath of its own.
    private func networkChanged(_ path: Network.NWPath) {
        guard path.status == .satisfied else {
            if !offline {
                offline = true
                PrivycsLog.log("OVPN: no network, waiting")
                currentClient?.pause()
            }
            return
        }
        // IPv6 routers come and go without the network changing.
        let routers = path.gateways.filter { if case .hostPort(.ipv4, _) = $0 { return true } else { return false } }
        let now = (path.availableInterfaces.first?.name ?? "") + routers.map { "\($0)" }.joined()
        let before = network
        network = now
        if offline {
            offline = false
            PrivycsLog.log("OVPN: network is back")
            currentClient?.resume()
        } else if let before, before != now {
            PrivycsLog.log("OVPN: network changed, connecting again")
            currentClient?.reconnect()
        }
    }
}
#endif
