import Foundation
import Crypto
#if canImport(CommonCrypto)
import CommonCrypto
#endif

/// Encrypted backup export/import — byte-compatible with the Android
/// `CloudBackupManager` so a backup made on one platform restores on the
/// other. AES-256-GCM with PBKDF2-HMAC-SHA256 (100k iterations) key
/// derivation; the on-disk JSON envelope is `{salt, iv, data, version}`
/// (all base64), and `data` = ciphertext‖tag exactly as Java's
/// `Cipher("AES/GCM/NoPadding")` emits it (the 16-byte GCM tag appended).
///
/// The desktop app writes its own envelope (`DesktopEnvelope`) and a payload
/// that differs in a few places; `decrypt` reads both.
public enum BackupManager {
    public static let version = 4
    static let iterations = 100_000
    static let saltLen = 16
    static let ivLen = 12          // GCM standard nonce
    static let tagLen = 16         // 128-bit GCM tag

    public enum BackupError: Error, LocalizedError {
        case unsupportedVersion(Int)
        case decryptFailed          // GCM auth failed = wrong passphrase / corrupted
        case payloadUnreadable      // decrypted OK but the JSON didn't match our models
        case malformed
        public var errorDescription: String? {
            switch self {
            case .unsupportedVersion(let v): return "Backup version \(v) is not supported by this app."
            case .decryptFailed: return "Wrong passphrase or corrupted backup file."
            case .payloadUnreadable: return "The backup decrypted, but its contents couldn't be read — it may be from a newer or incompatible version."
            case .malformed: return "The backup file is not a valid Privycs backup."
            }
        }
    }

    // MARK: Envelope + payload (Android wire shapes)

    struct Envelope: Codable {
        var salt: String
        var iv: String
        var data: String
        var version: Int
    }

    /// The envelope of the desktop app (`desktop/backup.go`). The nonce and
    /// data fields have other names, and the key takes 600k rounds.
    struct DesktopEnvelope: Codable {
        var version: Int
        var kdf: String         // "pbkdf2-sha256/600000"
        var cipher: String      // "aes-256-gcm"
        var salt: String
        var nonce: String
        var ciphertext: String

        /// Rounds named in `kdf`; nil for a KDF this app does not know. The
        /// upper bound keeps a crafted file from blocking the app for minutes.
        var rounds: Int? {
            let parts = kdf.split(separator: "/")
            guard parts.count == 2, parts[0] == "pbkdf2-sha256",
                  let n = Int(parts[1]), (1...5_000_000).contains(n) else { return nil }
            return n
        }
    }

    /// `{connections:[...], active_id}` — Android ConnectionRegistry.
    public struct ConnectionRegistry: Codable {
        public var connections: [SavedConnection]
        public var activeId: String
        public init(connections: [SavedConnection] = [], activeId: String = "") {
            self.connections = connections; self.activeId = activeId
        }
        enum CodingKeys: String, CodingKey { case connections; case activeId = "active_id" }
        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            connections = try c.decodeIfPresent([SavedConnection].self, forKey: .connections) ?? []
            activeId = try c.decodeIfPresent(String.self, forKey: .activeId) ?? ""
        }
    }

    /// `{pools:[...], active_id}` — Android PoolFile.
    public struct PoolFile: Codable {
        public var pools: [Pool]
        public var activeId: String
        public init(pools: [Pool] = [], activeId: String = "") {
            self.pools = pools; self.activeId = activeId
        }
        enum CodingKeys: String, CodingKey { case pools; case activeId = "active_id" }
        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            pools = try c.decodeIfPresent([Pool].self, forKey: .pools) ?? []
            activeId = try c.decodeIfPresent(String.self, forKey: .activeId) ?? ""
        }
    }

    /// v4 payload `{connections, settings, pools, networkRules}` (camelCase
    /// keys, matching kotlinx default property-name serialization).
    public struct Payload: Codable {
        public var connections: ConnectionRegistry
        public var settings: AppSettings
        public var pools: PoolFile?
        public var networkRules: [NetworkRule]
        /// Written by the desktop app. Not part of the file.
        public var fromDesktop = false
        public init(connections: ConnectionRegistry, settings: AppSettings,
                    pools: PoolFile? = nil, networkRules: [NetworkRule] = []) {
            self.connections = connections; self.settings = settings
            self.pools = pools; self.networkRules = networkRules
        }
        enum CodingKeys: String, CodingKey { case connections, settings, pools, networkRules }
        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            connections = try c.decode(ConnectionRegistry.self, forKey: .connections)
            settings = (try? c.decodeIfPresent(AppSettings.self, forKey: .settings)) ?? .default
            pools = try? c.decodeIfPresent(PoolFile.self, forKey: .pools)
            networkRules = (try? c.decodeIfPresent([NetworkRule].self, forKey: .networkRules)) ?? []
        }
    }

    // MARK: Export / import

    public static func export(_ payload: Payload, password: String) throws -> Data {
        let plaintext = try JSONEncoder().encode(payload)
        let salt = randomBytes(saltLen)
        let iv = randomBytes(ivLen)
        let keyBytes = PBKDF2.deriveSHA256(password: password, salt: salt,
                                           iterations: iterations, keyLength: 32)
        let key = SymmetricKey(data: keyBytes)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: try AES.GCM.Nonce(data: iv))
        // Java GCM output = ciphertext || tag.
        let blob = sealed.ciphertext + sealed.tag
        let env = Envelope(
            salt: Data(salt).base64EncodedString(),
            iv: Data(iv).base64EncodedString(),
            data: blob.base64EncodedString(),
            version: version
        )
        return try JSONEncoder().encode(env)
    }

    public static func decrypt(_ fileData: Data, password: String) throws -> Payload {
        let fields: (salt: String, iv: String, data: String)
        let rounds: Int
        let fromDesktop: Bool
        if let env = try? JSONDecoder().decode(Envelope.self, from: fileData) {
            if env.version > version { throw BackupError.unsupportedVersion(env.version) }
            fields = (env.salt, env.iv, env.data)
            rounds = iterations
            fromDesktop = false
        } else if let env = try? JSONDecoder().decode(DesktopEnvelope.self, from: fileData) {
            if env.version > version { throw BackupError.unsupportedVersion(env.version) }
            guard env.cipher == "aes-256-gcm", let n = env.rounds else { throw BackupError.malformed }
            fields = (env.salt, env.nonce, env.ciphertext)
            rounds = n
            fromDesktop = true
        } else {
            throw BackupError.malformed
        }
        guard let salt = Data(base64Encoded: fields.salt),
              let iv = Data(base64Encoded: fields.iv),
              let blob = Data(base64Encoded: fields.data), blob.count > tagLen else {
            throw BackupError.malformed
        }
        let keyBytes = PBKDF2.deriveSHA256(password: password, salt: [UInt8](salt),
                                           iterations: rounds, keyLength: 32)
        let key = SymmetricKey(data: keyBytes)
        let ct = Data(blob.prefix(blob.count - tagLen))
        let tag = Data(blob.suffix(tagLen))
        var plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(nonce: try AES.GCM.Nonce(data: iv),
                                            ciphertext: ct, tag: tag)
            plaintext = try AES.GCM.open(box, using: key)
        } catch {
            throw BackupError.decryptFailed
        }
        if fromDesktop { plaintext = normalizeDesktopPayload(plaintext) }
        // v2+ = Payload object; v1 = bare ConnectionRegistry.
        if var payload = try? JSONDecoder().decode(Payload.self, from: plaintext) {
            payload.fromDesktop = fromDesktop
            return payload
        }
        if let reg = try? JSONDecoder().decode(ConnectionRegistry.self, from: plaintext) {
            return Payload(connections: reg, settings: .default)
        }
        // Decryption succeeded (the passphrase was right) but the JSON didn't
        // decode into our models — a wire-format mismatch, NOT a bad passphrase.
        throw BackupError.payloadUnreadable
    }

    // MARK: Desktop payload

    /// Brings a desktop payload into the shape the models here expect:
    ///  - the rules are called `network_rules`, not `networkRules`
    ///  - pool members carry a config without an `id`
    ///  - Go writes empty lists as `null`, an unset time as year 1 and
    ///    times with fractions of a second
    ///  - `active_protocol` can be an empty string
    ///  - the first versions stored AmneziaWG as "wireguard" and knew only the
    ///    active protocol, not the active config
    /// Without this, pools and rules would be dropped without any message.
    static func normalizeDesktopPayload(_ plaintext: Data) -> Data {
        guard var root = (try? JSONSerialization.jsonObject(with: plaintext)) as? [String: Any] else {
            return plaintext
        }
        if let rules = root.removeValue(forKey: "network_rules") { root["networkRules"] = rules }

        func withID(_ config: [String: Any], _ fallback: String) -> [String: Any] {
            var c = config
            if (c["id"] as? String ?? "").isEmpty { c["id"] = fallback }
            if c["protocol"] as? String == "wireguard",
               ConfigImport.isAmneziaWG(c["config_content"] as? String ?? "") {
                c["protocol"] = "amneziawg"
            }
            return c
        }

        var registry = root["connections"] as? [String: Any] ?? [:]
        registry["connections"] = (registry["connections"] as? [Any] ?? [])
            .compactMap { $0 as? [String: Any] }
            .map { conn -> [String: Any] in
                var c = conn
                let id = c["id"] as? String ?? ""
                let old = (c["protocols"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
                let configs = old.enumerated().map { withID($0.element, "\(id)-\($0.offset)") }
                c["protocols"] = configs
                let active = c["active_protocol"] as? String ?? ""
                c["active_protocol"] = nil
                // The names are compared as stored, before the AmneziaWG change.
                if (c["active_config_id"] as? String ?? "").isEmpty,
                   let i = old.firstIndex(where: { $0["protocol"] as? String == active }) {
                    c["active_config_id"] = configs[i]["id"]
                }
                let last = c["last_connected"] as? String ?? ""
                c["last_connected"] = last.hasPrefix("0001-") ? "" :
                    last.replacingOccurrences(of: "\\.[0-9]+", with: "", options: .regularExpression)
                return c
            }
        root["connections"] = registry

        if var poolFile = root["pools"] as? [String: Any] {
            poolFile["pools"] = (poolFile["pools"] as? [Any] ?? [])
                .compactMap { $0 as? [String: Any] }
                .map { pool -> [String: Any] in
                    var p = pool
                    p["members"] = (p["members"] as? [Any] ?? [])
                        .compactMap { $0 as? [String: Any] }
                        .map { member -> [String: Any] in
                            var m = member
                            if let cfg = m["config"] as? [String: Any] {
                                m["config"] = withID(cfg, m["id"] as? String ?? "")
                            }
                            return m
                        }
                    return p
                }
            root["pools"] = poolFile
        }
        return (try? JSONSerialization.data(withJSONObject: root)) ?? plaintext
    }

    // MARK: Helpers

    static func randomBytes(_ n: Int) -> [UInt8] {
        var rng = SystemRandomNumberGenerator()   // CSPRNG on Apple + Linux
        return (0..<n).map { _ in UInt8.random(in: UInt8.min...UInt8.max, using: &rng) }
    }
}

/// PBKDF2-HMAC-SHA256. Uses the system's CommonCrypto; the pure-Swift version
/// on top of swift-crypto's HMAC stays for platforms without it. Produces the
/// same key as Java's `PBKDF2WithHmacSHA256` for UTF-8 passwords.
enum PBKDF2 {
    static func deriveSHA256(password: String, salt: [UInt8], iterations: Int, keyLength: Int) -> [UInt8] {
        #if canImport(CommonCrypto)
        // Several times faster, which matters for the desktop's 600k rounds.
        var key = [UInt8](repeating: 0, count: keyLength)
        let status = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count,
            salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
            UInt32(iterations), &key, keyLength)
        if status == Int32(kCCSuccess) { return key }
        #endif
        return deriveInSwift(password: password, salt: salt, iterations: iterations, keyLength: keyLength)
    }

    static func deriveInSwift(password: String, salt: [UInt8], iterations: Int, keyLength: Int) -> [UInt8] {
        let hLen = 32
        let pwKey = SymmetricKey(data: Array(password.utf8))
        let blocks = Int((Double(keyLength) / Double(hLen)).rounded(.up))
        var derived = [UInt8]()
        derived.reserveCapacity(blocks * hLen)
        for block in 1...max(1, blocks) {
            let be: [UInt8] = [
                UInt8((block >> 24) & 0xff), UInt8((block >> 16) & 0xff),
                UInt8((block >> 8) & 0xff), UInt8(block & 0xff),
            ]
            var u = [UInt8](HMAC<SHA256>.authenticationCode(for: Data(salt + be), using: pwKey))
            var t = u
            if iterations > 1 {
                for _ in 1..<iterations {
                    u = [UInt8](HMAC<SHA256>.authenticationCode(for: Data(u), using: pwKey))
                    for i in 0..<hLen { t[i] ^= u[i] }
                }
            }
            derived.append(contentsOf: t)
        }
        return Array(derived.prefix(keyLength))
    }
}
