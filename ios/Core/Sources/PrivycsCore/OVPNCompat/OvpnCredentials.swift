import Foundation

/// User name and password for OpenVPN profiles with `auth-user-pass`.
///
/// Saved credentials live inside the profile text as a standard
/// <auth-user-pass> block, so they share its storage, backup and deletion.
/// Desktop (openvpn_credentials.go) and Android (OvpnCredentials.kt) read and
/// write the same block.
public enum OvpnCredentials {
    public struct Auth: Equatable, Sendable {
        /// The profile asks for a user name and password.
        public var needed = false
        public var user = ""
        public var pass = ""
        /// The user has to be asked before connecting.
        public var missing: Bool { needed && user.isEmpty }
    }

    private static let tag = "auth-user-pass"

    // Swift treats "\r\n" as one character, so splitting the String itself
    // would not separate the lines of a Windows file.
    private static func lines(_ text: String) -> [String] {
        text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }
    }

    /// The profile with a bare directive in place of whatever it says about
    /// the login, and what it said.
    public static func split(_ content: String) -> (bare: String, auth: Auth) {
        var auth = Auth()
        var out: [String] = [], inline: [String] = []
        var block = ""
        for raw in lines(content) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let word = line.components(separatedBy: .whitespaces).first ?? ""
            let login = block == tag || (block.isEmpty && (line == "<\(tag)>" || word == tag))
            if !block.isEmpty {
                let closed = line == "</\(block)>"
                if block == tag && !closed { inline.append(raw.hasSuffix("\r") ? String(raw.dropLast()) : raw) }
                if closed { block = "" }
            } else if line.hasPrefix("<") && !line.hasPrefix("</") && line.hasSuffix(">") {
                block = String(line.dropFirst().dropLast())
            }
            if !login {
                out.append(raw)
            } else if !auth.needed {
                auth.needed = true
                out.append(tag)
            }
        }
        if inline.count >= 2 && !inline[0].isEmpty {
            auth.user = inline[0]
            auth.pass = inline[1]
        }
        return (out.joined(separator: "\n"), auth)
    }

    /// Puts credentials into a profile that asks for them; an empty user
    /// removes them.
    public static func with(_ content: String, user: String, pass: String) -> String {
        let (bare, auth) = split(content)
        guard auth.needed, !user.isEmpty else { return bare }
        var all = lines(bare)
        if let i = all.firstIndex(of: tag) { all[i] = "<\(tag)>\n\(user)\n\(pass)\n</\(tag)>" }
        return all.joined(separator: "\n")
    }

    /// Carries saved credentials over to a new version of a profile that still
    /// asks for them and brings none.
    public static func keep(_ old: String, in updated: String) -> String {
        let before = split(old).auth
        guard !before.user.isEmpty, split(updated).auth.missing else { return updated }
        return with(updated, user: before.user, pass: before.pass)
    }

    /// Compares profiles regardless of saved credentials.
    public static func same(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let x = split(a), y = split(b)
        return x.auth.needed && y.auth.needed && x.bare == y.bare
    }

    public static func valid(user: String, pass: String) -> Bool {
        !user.isEmpty && !(user + pass).unicodeScalars.contains { $0 == "\n" || $0 == "\r" || $0 == "\0" }
    }

    /// A profile without one logs in with the password alone.
    public static func hasClientCert(_ content: String) -> Bool {
        lines(content).contains { raw in
            let word = raw.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .whitespaces).first
            return ["<cert>", "cert", "<pkcs12>", "pkcs12"].contains(word)
        }
    }

    // MARK: Problems the tunnel extension reports to the app

    public struct Problem: Equatable, Sendable {
        public let rejected: Bool
        public let connectionID: String
        public let configID: String

        public init(rejected: Bool, connectionID: String, configID: String) {
            self.rejected = rejected
            self.connectionID = connectionID
            self.configID = configID
        }
    }

    private static let errorPrefix = "openvpn_login:"

    /// The extension has no translations; the app turns this into words.
    public static func errorText(_ p: Problem) -> String {
        errorPrefix + [p.rejected ? "rejected" : "missing", p.connectionID, p.configID].joined(separator: "|")
    }

    public static func problem(fromError text: String) -> Problem? {
        guard let r = text.range(of: errorPrefix) else { return nil }
        let parts = text[r.upperBound...].components(separatedBy: "|")
        guard parts.count == 3 else { return nil }
        return Problem(rejected: parts[0] == "rejected", connectionID: parts[1], configID: parts[2])
    }
}

/// Logins a server has rejected, shared by app and tunnel extension. A connect
/// the user did not start must not repeat them, or iOS on-demand would lock
/// the account. Holds ids only.
public enum OvpnLoginState {
    private static let refusedKey = "privycs.ovpnLogin.refused"
    private static let notifiedKey = "privycs.ovpnLogin.notified"
    private static var defaults: UserDefaults? { UserDefaults(suiteName: PrivycsLog.appGroup) }

    /// All servers of a pool share one login.
    public static func key(connectionID: String, configID: String) -> String {
        connectionID.hasPrefix("pool:") ? connectionID : configID
    }

    public static func isRefused(_ key: String) -> Bool { contains(refusedKey, key) }
    public static func markRefused(_ key: String) { add(refusedKey, key) }

    /// True the first time only: on-demand tries again and again.
    public static func shouldNotify(_ key: String) -> Bool {
        if contains(notifiedKey, key) { return false }
        add(notifiedKey, key)
        return true
    }

    /// The user connects or has entered a new login.
    public static func reset(_ key: String) {
        for list in [refusedKey, notifiedKey] where contains(list, key) {
            defaults?.set((defaults?.stringArray(forKey: list) ?? []).filter { $0 != key }, forKey: list)
        }
    }

    private static func contains(_ list: String, _ key: String) -> Bool {
        defaults?.stringArray(forKey: list)?.contains(key) ?? false
    }

    private static func add(_ list: String, _ key: String) {
        guard !contains(list, key) else { return }
        defaults?.set((defaults?.stringArray(forKey: list) ?? []) + [key], forKey: list)
    }
}
