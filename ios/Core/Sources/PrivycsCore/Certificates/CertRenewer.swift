import Foundation

/// Renews client certificates in profiles that came from the gateway.
///
/// The gateway issues a new certificate 30 days before the old one ends and
/// keeps the old one valid until then. This only changes the stored profile
/// text, which the next connect reads, so a running tunnel is not touched.
/// Everything outside is passed in, so the rules can be tested off a Mac.
public actor CertRenewer {

    // ProtocolConfig is a plain struct that is not marked Sendable.
    public struct Saved: @unchecked Sendable {
        public let connectionID: String
        public let connectionName: String
        public let config: ProtocolConfig
        public init(connectionID: String, connectionName: String, config: ProtocolConfig) {
            self.connectionID = connectionID
            self.connectionName = connectionName
            self.config = config
        }
    }

    /// The gateway answered with an error status.
    public struct HTTPStatus: Error {
        public let code: Int
        public init(code: Int) { self.code = code }
    }

    public enum Kind: String, Codable, Sendable {
        case expiring, expired, authFailed, accessDenied, notFound
    }

    public struct Notice: Equatable, Hashable, Sendable {
        public let kind: Kind
        public let name: String
        public let proto: VpnProtocol
        public let expiresAt: Date
    }

    public struct Environment: Sendable {
        /// nil when the profiles cannot be read now (device locked).
        public var saved: @Sendable () async -> [Saved]?
        public var pools: @Sendable () async -> [(name: String, configs: [ProtocolConfig])]
        /// Swaps the text only if it is still `expected`; false when not stored.
        public var replace: @Sendable (_ item: Saved, _ content: String) async -> Bool
        public var fetch: @Sendable (_ proto: String, _ id: Int) async throws -> String
        /// Changes with gateway and API key; empty when fetching is not possible.
        public var access: @Sendable () async -> String
        public var loadState: @Sendable () -> Data?
        public var saveState: @Sendable (Data) -> Void
        public var log: @Sendable (String) -> Void
        public var now: @Sendable () -> Date
        public var p12: @Sendable (Data, String) -> Data?

        public init(
            saved: @escaping @Sendable () async -> [Saved]?,
            pools: @escaping @Sendable () async -> [(name: String, configs: [ProtocolConfig])],
            replace: @escaping @Sendable (Saved, String) async -> Bool,
            fetch: @escaping @Sendable (String, Int) async throws -> String,
            access: @escaping @Sendable () async -> String,
            loadState: @escaping @Sendable () -> Data?,
            saveState: @escaping @Sendable (Data) -> Void,
            log: @escaping @Sendable (String) -> Void,
            now: @escaping @Sendable () -> Date = { Date() },
            p12: @escaping @Sendable (Data, String) -> Data? = { CertProfile.readP12($0, $1) }
        ) {
            self.saved = saved
            self.pools = pools
            self.replace = replace
            self.fetch = fetch
            self.access = access
            self.loadState = loadState
            self.saveState = saveState
            self.log = log
            self.now = now
            self.p12 = p12
        }
    }

    private struct Attempt: Codable {
        var next: Date
        var problem: Kind?
    }

    private struct Stored {
        let saved: Saved
        let gatewayID: Int?
        let expiresAt: Date
    }

    private static let hour: TimeInterval = 3600
    private static let day: TimeInterval = 24 * hour
    private static let renewBefore = 30 * day
    private static let warnBefore = 7 * day

    public private(set) var notices: [Notice] = []
    /// Counts replaced profiles, so that holders of a copy know when to reload.
    public private(set) var generation = 0

    private let env: Environment
    private var attempts: [String: Attempt]
    private var forced: [String: Date] = [:]
    private var offlineUntil = Date.distantPast
    private var lastCheck = Date.distantPast
    private var lastAccess: String?
    private var running = false

    public init(_ env: Environment) {
        self.env = env
        attempts = env.loadState().flatMap { try? JSONDecoder().decode([String: Attempt].self, from: $0) } ?? [:]
    }

    /// App start, return to the foreground and the background task.
    public func checkIfDue() async {
        let since = env.now().timeIntervalSince(lastCheck)
        if since >= 0, since < Self.hour, await env.access() == lastAccess { return }
        await check()
    }

    /// The gateway may only be reachable through the tunnel that just came up.
    public func checkAfterConnect() async {
        offlineUntil = .distantPast
        await check()
    }

    /// `force` ignores the once-a-day limit: a connection depends on the result.
    public func check(connectionID: String? = nil, force: Bool = false) async {
        // An actor lets other calls in at every await. One check at a time.
        for _ in 0..<40 where running { try? await Task.sleep(nanoseconds: 200_000_000) }
        guard !running else { return }
        running = true
        defer { running = false }

        let access = await env.access()
        guard let all = await env.saved() else { return }
        if let lastAccess, lastAccess != access {
            // Other key or gateway: what the old one answered no longer counts.
            attempts = [:]
            offlineUntil = .distantPast
            persist()
        }
        lastAccess = access
        if connectionID == nil { lastCheck = env.now() }

        if !access.isEmpty {
            let due = stored(all).filter {
                (connectionID == nil || $0.saved.connectionID == connectionID)
                    && $0.gatewayID != nil && $0.expiresAt.timeIntervalSince(env.now()) <= Self.renewBefore
            }
            // The same id can be saved in several connections.
            for (id, copies) in Dictionary(grouping: due, by: { $0.saved.config.id }).sorted(by: { $0.key < $1.key }) {
                guard mayTry(id, force: force) else { continue }
                guard await renew(id, copies) else { break } // offline: the others would fail too
            }
        }
        await updateNotices(await env.saved() ?? all)
    }

    /// A profile was imported, replaced or deleted: do not wait for the next check.
    public func refreshNotices() async {
        for _ in 0..<40 where running { try? await Task.sleep(nanoseconds: 200_000_000) }
        guard !running else { return } // that check ends with fresh notices
        running = true
        defer { running = false }
        if let all = await env.saved() { await updateNotices(all) }
    }

    private func stored(_ all: [Saved]) -> [Stored] {
        all.compactMap { s in
            guard let cert = CertProfile.clientCert(s.config.protocol, s.config.configContent, p12: env.p12) else { return nil }
            return Stored(saved: s, gatewayID: CertProfile.gatewayID(s.config.id, s.config.protocol), expiresAt: cert.notAfter)
        }
    }

    private func mayTry(_ id: String, force: Bool) -> Bool {
        let now = env.now()
        if force {
            if let last = forced[id], (0..<60).contains(now.timeIntervalSince(last)) { return false }
            forced[id] = now
            return true
        }
        let wait = attempts[id]?.next.timeIntervalSince(now) ?? 0
        // Further ahead than one pause means the clock was wrong back then.
        return !(wait > 0 && wait <= Self.day) && now >= offlineUntil
    }

    /// False when the gateway could not be reached.
    private func renew(_ id: String, _ copies: [Stored]) async -> Bool {
        let first = copies[0]
        let fetched: String
        do {
            fetched = try await env.fetch(first.saved.config.protocol.rawValue, first.gatewayID!)
        } catch let error as HTTPStatus {
            env.log("\(id) not renewed, gateway answered HTTP \(error.code)")
            remember(id, [401: .authFailed, 403: .accessDenied, 404: .notFound][error.code])
            return true
        } catch {
            if Task.isCancelled { return false } // background time is over
            env.log("\(id) not renewed, gateway not reachable")
            offlineUntil = env.now().addingTimeInterval(Self.hour)
            return false
        }
        for copy in copies {
            let config = copy.saved.config
            do {
                let merged = try CertProfile.renewed(config.protocol, current: config.configContent, fetched: fetched, p12: env.p12)
                if await env.replace(copy.saved, merged) {
                    generation += 1
                    env.log("\(id) renewed; used from the next connect")
                } else {
                    env.log("\(id) kept as it is: not stored")
                }
            } catch {
                env.log("\(id) kept as it is: \((error as? CertProfile.NotUsable)?.reason ?? "error")")
            }
        }
        remember(id, nil)
        return true
    }

    private func remember(_ id: String, _ problem: Kind?) {
        attempts[id] = Attempt(next: env.now().addingTimeInterval(Self.day), problem: problem)
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(attempts) { env.saveState(data) }
    }

    private func updateNotices(_ all: [Saved]) async {
        func kind(_ end: Date, _ problem: Kind?) -> Kind? {
            let left = end.timeIntervalSince(env.now())
            if let problem, left <= Self.renewBefore { return problem }
            return left <= 0 ? .expired : left <= Self.warnBefore ? .expiring : nil
        }
        let perProtocol = Dictionary(grouping: all) { "\($0.connectionID)|\($0.config.protocol.rawValue)" }.mapValues(\.count)
        func name(_ s: Saved) -> String { // with several of a kind, say which one
            let label = s.config.nickname.isEmpty ? s.config.filename : s.config.nickname
            let several = perProtocol["\(s.connectionID)|\(s.config.protocol.rawValue)", default: 0] > 1
            return several && !label.isEmpty ? "\(s.connectionName) – \(label)" : s.connectionName
        }
        var result: [Notice] = stored(all).compactMap { s in
            kind(s.expiresAt, s.gatewayID == nil ? nil : attempts[s.saved.config.id]?.problem).map {
                Notice(kind: $0, name: name(s.saved), proto: s.saved.config.protocol, expiresAt: s.expiresAt)
            }
        }
        // Pool members come from files, so they are only watched. One notice per
        // pool and protocol, with the date that comes first.
        for pool in await env.pools() {
            for (proto, configs) in Dictionary(grouping: pool.configs, by: { $0.protocol }) {
                let end = configs.compactMap { CertProfile.clientCert(proto, $0.configContent, p12: env.p12)?.notAfter }.min()
                if let end, let k = kind(end, nil) {
                    result.append(Notice(kind: k, name: pool.name, proto: proto, expiresAt: end))
                }
            }
        }
        notices = result.sorted { $0.expiresAt < $1.expiresAt }
    }
}
