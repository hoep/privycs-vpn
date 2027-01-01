import PrivycsCore
import SwiftUI
import UserNotifications

/// What the user has to enter before an OpenVPN profile can connect.
struct CredentialRequest: Identifiable, Equatable {
    let id = UUID()
    /// "pool:<id>" for a pool: all its servers share one login.
    let connectionID: String
    let configID: String
    let name: String
    var username = ""
    var rejected = false
    /// Connect once answered; false when the user only edits.
    var connect = true

    var isPool: Bool { connectionID.hasPrefix("pool:") }
    var key: String { OvpnLoginState.key(connectionID: connectionID, configID: configID) }
}

/// Stops a connect that cannot work without the user.
struct CredentialsNeeded: LocalizedError {
    let problem: OvpnCredentials.Problem
    var errorDescription: String? { Self.text(rejected: problem.rejected) }

    static func text(rejected: Bool) -> String {
        rejected
            ? loc("The server rejected the user name or password.")
            : loc("User name and password are needed for this connection.")
    }
}

extension OpenVPNFault {
    var text: String {
        switch self {
        case .weakCipher: return loc("The server only offers outdated encryption that is no longer secure. Ask its administrator to enable AES-256-GCM.")
        case .weakCertificate: return loc("The server’s certificate is no longer secure (short key or old signature). Ask its administrator for a new one.")
        case .untrustedServer: return loc("The server’s certificate does not match this profile or has expired.")
        }
    }
}

extension ProtocolConfig {
    /// Asks for a user name and password, saved or not.
    var wantsLogin: Bool { `protocol` == .openvpn && OvpnCredentials.split(configContent).auth.needed }
}

extension AppState {
    /// Shows a failed connect. A missing or rejected login opens the dialog;
    /// an automatic connect does that only once until it is answered.
    func connectFailed(_ error: Error, automatic: Bool) {
        connectError = error.localizedDescription
        if let needed = error as? CredentialsNeeded { ask(needed.problem, automatic: automatic) }
    }

    /// The start returns before the server has checked the login, and
    /// on-demand works without the app. The extension leaves a note.
    func checkLoginProblem() {
        let error = TunnelStatsStore.read()?.lastError ?? ""
        if let fault = OpenVPNFault(fromError: error) {
            TunnelStatsStore.clear()
            connectError = fault.text
            return
        }
        guard let problem = OvpnCredentials.problem(fromError: error) else { return }
        TunnelStatsStore.clear()
        connectError = CredentialsNeeded.text(rejected: problem.rejected)
        ask(problem, automatic: true)
    }

    private func ask(_ problem: OvpnCredentials.Problem, automatic: Bool) {
        editLogin(connectionID: problem.connectionID, configID: problem.configID,
                  rejected: problem.rejected, connect: true, automatic: automatic)
    }

    func editLogin(connectionID: String, configID: String, rejected: Bool = false,
                   connect: Bool = false, automatic: Bool = false) {
        let key = OvpnLoginState.key(connectionID: connectionID, configID: configID)
        if automatic && askedLogins.contains(key) { return }
        let name: String, content: String?
        if connectionID.hasPrefix("pool:") {
            guard let pool = pools.first(where: { "pool:\($0.id)" == connectionID }) else { return }
            name = pool.name
            content = pool.members.first { $0.config.wantsLogin }?.configContent
        } else {
            guard let conn = connections.first(where: { $0.id == connectionID }) else { return }
            name = conn.name
            content = conn.protocols.first { $0.id == configID }?.configContent
        }
        askedLogins.insert(key)
        credentialRequest = CredentialRequest(
            connectionID: connectionID, configID: configID, name: name,
            username: tunnelManager.sessionLogins[key]?.user ?? OvpnCredentials.split(content ?? "").auth.user,
            rejected: rejected, connect: connect)
    }

    /// Stores the login in the profile, or only until the app ends.
    func answer(_ request: CredentialRequest, user: String, pass: String, save: Bool) async -> Bool {
        func stored(_ content: String) -> String {
            OvpnCredentials.with(content, user: save ? user : "", pass: save ? pass : "")
        }
        do {
            if request.isPool {
                guard var pool = try await poolRepo.loadAll().first(where: { "pool:\($0.id)" == request.connectionID }) else { return false }
                for i in pool.members.indices where pool.members[i].config.wantsLogin {
                    pool.members[i].configContent = stored(pool.members[i].configContent)
                }
                try await poolRepo.save(pool)
                pools = try await poolRepo.loadAll()
                // A rotation saves this copy.
                if activePool?.id == pool.id { activePool?.members = pool.members }
            } else {
                guard let old = try await connectionRepo.configContent(
                    connectionID: request.connectionID, configID: request.configID) else { return false }
                let new = stored(old)
                if new != old {
                    guard try await connectionRepo.replaceConfigContent(
                        connectionID: request.connectionID, configID: request.configID,
                        expected: old, content: new) else { return false }
                }
                connections = try await connectionRepo.loadAll()
            }
        } catch {
            return false
        }
        tunnelManager.sessionLogins[request.key] = save ? nil : (user: user, pass: pass)
        askedLogins.remove(request.key)
        OvpnLoginState.reset(request.key)
        credentialRequest = nil
        // On-demand may need the user later, when the app is not open.
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        if request.connect {
            selectedTargetID = request.connectionID
            await connectSelected()
        }
        return true
    }
}

/// User name and password for OpenVPN.
struct CredentialsSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let request: CredentialRequest
    @State private var user: String
    @State private var pass = ""
    @State private var save = true
    @State private var busy = false
    @State private var failed = false

    init(request: CredentialRequest) {
        self.request = request
        _user = State(initialValue: request.username)
    }

    var body: some View {
        AdaptiveNavStack {
            Form {
                Section {
                    TextField("User name", text: $user)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField("Password", text: $pass)
                    Toggle("Save", isOn: $save)
                } header: {
                    Text(request.isPool
                        ? loc("The servers in “\(request.name)” need a user name and password.")
                        : loc("“\(request.name)” needs a user name and password."))
                        .textCase(nil)
                } footer: {
                    if failed {
                        Text("Could not save. Please try again.").foregroundStyle(PrivycsColor.error)
                    } else if request.rejected {
                        Text(CredentialsNeeded.text(rejected: true)).foregroundStyle(PrivycsColor.error)
                    }
                }
            }
            .navigationTitle(loc("OpenVPN sign-in"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .pvcsTrailing) {
                    Button {
                        Task {
                            busy = true
                            failed = !(await appState.answer(request, user: user, pass: pass, save: save))
                            busy = false
                        }
                    } label: {
                        if request.connect { Text("Connect") } else { Text("Apply") }
                    }
                    .disabled(busy || !OvpnCredentials.valid(user: user, pass: pass))
                }
                ToolbarItem(placement: .pvcsLeading) { Button("Cancel") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 300)
        #endif
    }
}
