import Foundation
import NetworkExtension
import PrivycsCore
import SwiftUI

/// Connects `CertRenewer` to the app's storage, the gateway and the VPN
/// profiles saved in the system. Static, because the background task can run
/// without any window and therefore without `AppState`.
enum CertRenewal {

    private static let connections = ConnectionRepository()
    private static var defaults: UserDefaults { UserDefaults(suiteName: KeychainSecretStore.defaultAppGroup) ?? .standard }
    private static let stateKey = "privycs.certRenewal.v1"
    /// Ids ("<connection>|<config>") whose system profile still has the old certificate.
    private static let outdatedKey = "privycs.certRenewal.outdated.v1"

    static let renewer = CertRenewer(CertRenewer.Environment(
        saved: {
            guard let all = try? await connections.loadAll() else { return nil }
            return all.flatMap { c in
                c.protocols.map { CertRenewer.Saved(connectionID: c.id, connectionName: c.name, config: $0) }
            }
        },
        pools: {
            ((try? await PoolRepository().loadAll()) ?? []).map { ($0.name, $0.members.map(\.config)) }
        },
        replace: { item, content in
            guard (try? await connections.replaceConfigContent(
                connectionID: item.connectionID, configID: item.config.id,
                expected: item.config.configContent, content: content)) == true else { return false }
            let key = "\(item.connectionID)|\(item.config.id)"
            defaults.set(Array(Set(outdated + [key])), forKey: outdatedKey)
            return true
        },
        fetch: { proto, id in
            guard let settings = try? await SettingsRepository().current(),
                  let url = URL(string: settings.gatewayURL) else { throw GatewayError.invalidResponse }
            // Ephemeral: the answer holds a private key and must not reach the
            // disk cache. The limit also bounds how long a connect waits.
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForResource = 8
            let session = URLSession(configuration: config)
            defer { session.finishTasksAndInvalidate() }
            do {
                return try await GatewayAPIClient(gatewayURL: url, apiKey: settings.apiKey, session: session)
                    .fetchConfig(protocolRaw: proto, configID: id)
            } catch GatewayError.httpStatus(let code, _) {
                throw CertRenewer.HTTPStatus(code: code)
            }
        },
        access: {
            // A Pro feature like the gateway download itself.
            guard let s = try? await SettingsRepository().current(), !s.gatewayURL.isEmpty, !s.apiKey.isEmpty,
                  await EntitlementRepository().proGateAllowed() else { return "" }
            return "\(s.gatewayURL) \(s.apiKey)"
        },
        loadState: { defaults.data(forKey: stateKey) },
        saveState: { defaults.set($0, forKey: stateKey) },
        log: { PrivycsLog.log("certificate: \($0)") }
    ))

    private static var outdated: [String] { defaults.stringArray(forKey: outdatedKey) ?? [] }

    /// Runs in the background, possibly without `AppState`.
    static func runInBackground() async {
        await renewer.checkIfDue()
        await updateSystemProfiles()
    }

    // MARK: - Before a connect

    struct Expired: LocalizedError {
        let date: Date
        var errorDescription: String? { loc("The certificate expired on \(day(date)). A new profile is needed.") }
    }

    /// A server refuses a client certificate that has ended without an answer,
    /// which looks like a timeout. So look first: renew it, or say so.
    static func usable(_ config: ProtocolConfig, connectionID: String) async throws -> ProtocolConfig {
        guard let end = CertProfile.expiredSince(config.protocol, config.configContent) else { return config }
        await renewer.check(connectionID: connectionID, force: true)
        if let renewed = (try? await connections.loadAll())?
            .first(where: { $0.id == connectionID })?.protocols.first(where: { $0.id == config.id }),
           CertProfile.expiredSince(renewed.protocol, renewed.configContent) == nil {
            return renewed
        }
        throw Expired(date: end)
    }

    // MARK: - System profiles

    /// iOS keeps its own copy of the profile for on-demand, the Settings switch
    /// and the widget. Bring it up to date, but never while that tunnel runs:
    /// saving could interrupt it. What has to wait stays in the list.
    @MainActor static func updateSystemProfiles() async {
        let waiting = outdated
        guard !waiting.isEmpty, let all = try? await connections.loadAll(),
              let managers = try? await NETunnelProviderManager.loadAllFromPreferences() else { return }
        var done: Set<String> = []
        for key in waiting {
            guard let conn = all.first(where: { key.hasPrefix("\($0.id)|") }),
                  let config = conn.protocols.first(where: { key == "\(conn.id)|\($0.id)" }) else {
                done.insert(key) // deleted meanwhile
                continue
            }
            let finished = config.protocol == .ipsec
                ? await updateIPSec(conn, config)
                : await updateTunnelProvider(managers, conn, config)
            if finished { done.insert(key) }
        }
        defaults.set(outdated.filter { !done.contains($0) }, forKey: outdatedKey)
    }

    @MainActor private static func idle(_ manager: NEVPNManager) -> Bool {
        let s = manager.connection.status
        return s == .disconnected || s == .invalid
    }

    @MainActor private static func updateTunnelProvider(
        _ managers: [NETunnelProviderManager], _ conn: SavedConnection, _ config: ProtocolConfig
    ) async -> Bool {
        var finished = true
        for m in managers {
            guard let proto = m.protocolConfiguration as? NETunnelProviderProtocol,
                  var values = proto.providerConfiguration,
                  values["connection_id"] as? String == conn.id, values["config_id"] as? String == config.id,
                  values["config_content"] as? String != config.configContent else { continue }
            guard idle(m) else { finished = false; continue }
            values["config_content"] = config.configContent
            proto.providerConfiguration = values
            m.protocolConfiguration = proto
            do { try await m.saveToPreferences() } catch { finished = false }
        }
        return finished
    }

    /// All IPSec connections share one slot, so check first whose it is.
    @MainActor private static func updateIPSec(_ conn: SavedConnection, _ config: ProtocolConfig) async -> Bool {
        let m = NEVPNManager.shared()
        guard idle(m) else { return false }
        do {
            try await m.loadFromPreferences()
            let profile = try SswanProfile.parse(config.configContent)
            guard m.localizedDescription == conn.name,
                  let proto = m.protocolConfiguration as? NEVPNProtocolIKEv2,
                  proto.serverAddress == profile.remote.addr,
                  (proto.localIdentifier ?? "") == (profile.local.id ?? "") else { return true }
            guard idle(m) else { return false }
            #if os(macOS)
            // The next connect writes the new certificate. Doing it here as well
            // would ask for an administrator twice; only on-demand needs it now.
            if !m.isOnDemandEnabled { return true }
            #endif
            #if os(macOS)
            guard let p12 = profile.pkcs12Data else { return true }
            MacIdentity.apply(proto, p12: p12, password: profile.local.p12Password)
            #else
            proto.identityData = profile.pkcs12Data
            proto.identityDataPassword = profile.local.p12Password
            #endif
            m.protocolConfiguration = proto
            try await m.saveToPreferences()
            return true
        } catch {
            return false
        }
    }

    // MARK: - Texts

    static func day(_ date: Date) -> String {
        let f = DateFormatter()
        let code = LanguageManager.currentCode
        f.locale = code.isEmpty ? .autoupdatingCurrent : Locale(identifier: code)
        f.dateStyle = .medium
        f.timeStyle = .none
        return f.string(from: date)
    }

    static func text(_ n: CertRenewer.Notice) -> String {
        let date = day(n.expiresAt)
        switch n.kind {
        case .expiring: return loc("The certificate expires on \(date). Import a new profile before then.")
        case .expired: return loc("The certificate expired on \(date). Import a new profile to connect again.")
        case .authFailed: return loc("The certificate (expiry: \(date)) could not be renewed: the gateway rejected the API key. Check it in Settings.")
        case .accessDenied: return loc("The certificate (expiry: \(date)) could not be renewed: the gateway denied access. Ask your administrator.")
        case .notFound: return loc("The certificate (expiry: \(date)) could not be renewed: this device no longer exists on the gateway. Ask your administrator.")
        }
    }

    /// The tunnel extension has no translations and reports only the date.
    static func readable(_ error: String) -> String {
        if let p = OvpnCredentials.problem(fromError: error) { return CredentialsNeeded.text(rejected: p.rejected) }
        if let fault = OpenVPNFault(fromError: error) { return fault.text }
        guard let r = error.range(of: CertProfile.expiredErrorPrefix),
              let date = CertProfile.expiryDate(fromError: String(error[r.upperBound...].prefix(10))) else { return error }
        return Expired(date: date).localizedDescription
    }
}

/// Client certificates that need the user. Shows nothing when all is well.
struct CertNoticesView: View {
    let notices: [CertRenewer.Notice]
    /// Until the app restarts or the notice changes.
    @State private var hidden: Set<CertRenewer.Notice> = []

    var body: some View {
        // The first ones are the most urgent; more would hide the screen.
        ForEach(Array(notices.filter { !hidden.contains($0) }.prefix(3)), id: \.self) { n in
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(PrivycsColor.error)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "\(n.name) (\(n.proto.displayName))").font(PrivycsFont.ui(13, .semibold))
                    Text(verbatim: CertRenewal.text(n)).font(PrivycsFont.ui(13))
                }
                .foregroundStyle(PrivycsColor.onSurface)
                Spacer()
                Button { hidden.insert(n) } label: {
                    Image(systemName: "xmark").font(.system(size: 13)).foregroundStyle(.secondary)
                        .frame(width: 32, height: 32).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: loc("Dismiss")))
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 12).fill(PrivycsColor.error.opacity(0.12)))
        }
    }
}
