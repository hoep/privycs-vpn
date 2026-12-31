import XCTest
@testable import PrivycsCore

final class BackupManagerTests: XCTestCase {

    // Standard PBKDF2-HMAC-SHA256 known-answer vectors. If these pass, the
    // pure-Swift PBKDF2 derives the SAME key as Java's PBKDF2WithHmacSHA256
    // — the prerequisite for cross-platform backup restore with Android.
    func testPBKDF2KAT_oneIteration() {
        let dk = PBKDF2.deriveSHA256(password: "password", salt: Array("salt".utf8),
                                     iterations: 1, keyLength: 32)
        XCTAssertEqual(hex(dk),
            "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b")
    }

    func testPBKDF2KAT_twoIterations() {
        let dk = PBKDF2.deriveSHA256(password: "password", salt: Array("salt".utf8),
                                     iterations: 2, keyLength: 32)
        XCTAssertEqual(hex(dk),
            "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43")
    }

    func testBackupRoundTrip() throws {
        let payload = BackupManager.Payload(
            connections: BackupManager.ConnectionRegistry(connections: [
                SavedConnection(id: "c1", name: "Home", protocols: [
                    ProtocolConfig(id: "p1", protocol: .wireguard, filename: "wg.conf",
                                   serverAddress: "h:51820")
                ], activeConfigID: "p1")
            ], activeId: "c1"),
            settings: .default,
            pools: BackupManager.PoolFile(pools: [], activeId: ""),
            networkRules: [NetworkRule(id: "r1", matchType: .any, action: .noVpn)]
        )
        let blob = try BackupManager.export(payload, password: "secret123")
        let decoded = try BackupManager.decrypt(blob, password: "secret123")
        XCTAssertEqual(decoded.connections.connections.first?.id, "c1")
        XCTAssertEqual(decoded.connections.connections.first?.protocols.first?.serverAddress, "h:51820")
        XCTAssertEqual(decoded.networkRules.first?.id, "r1")
    }

    func testWrongPassphraseFails() throws {
        let payload = BackupManager.Payload(
            connections: BackupManager.ConnectionRegistry(),
            settings: .default
        )
        let blob = try BackupManager.export(payload, password: "right")
        XCTAssertThrowsError(try BackupManager.decrypt(blob, password: "wrong"))
    }

    func testEnvelopeShape() throws {
        let blob = try BackupManager.export(
            BackupManager.Payload(connections: BackupManager.ConnectionRegistry(), settings: .default),
            password: "p")
        let json = String(data: blob, encoding: .utf8) ?? ""
        XCTAssertTrue(json.contains("\"salt\""))
        XCTAssertTrue(json.contains("\"iv\""))
        XCTAssertTrue(json.contains("\"data\""))
        XCTAssertTrue(json.contains("\"version\""))
    }

    // MARK: Desktop backups

    /// Written by the desktop app's own export code, with made-up content.
    private static let desktopBackup = #"""
    {"version": 4, "kdf": "pbkdf2-sha256/600000", "cipher": "aes-256-gcm", "salt": "0nBVFOzKaoiraaRhg5mVsw==", "nonce": "HD6zhD8fx42dllks", "ciphertext": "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"}
    """#
    private static let desktopPassphrase = "korrekt-Pferd-ü"

    func testDesktopBackupRestores() throws {
        let p = try BackupManager.decrypt(Data(Self.desktopBackup.utf8), password: Self.desktopPassphrase)
        XCTAssertEqual(p.connections.connections.map(\.name), ["Büro", "Leer"])
        let c = p.connections.connections[0]
        XCTAssertEqual(c.protocols.map(\.id), ["p1", "c1-1"])
        XCTAssertEqual(c.protocols[0].serverAddress, "vpn.example.com:51820")
        XCTAssertEqual(c.mtuOverride, ["wireguard": 1380])
        XCTAssertEqual(c.lastConnectedAt, SavedConnection.rfc3339.date(from: "2026-12-01T09:20:30Z"))
        XCTAssertNil(p.connections.connections[1].lastConnectedAt)
        XCTAssertNil(p.connections.connections[1].activeProtocol)
        XCTAssertEqual(p.pools?.pools.first?.members.first?.config.id, "m1")
        XCTAssertEqual(p.pools?.pools.first?.policy, .roundRobin)
        XCTAssertEqual(p.networkRules.first?.targetId, "pool1")
        XCTAssertEqual(p.settings.dnsOverride, "9.9.9.9")
        XCTAssertTrue(p.settings.networkRulesEnabled)
        XCTAssertTrue(p.fromDesktop)
    }

    /// Version 1 (April 2026): no config ids, no pools, no rules.
    func testFirstDesktopFormat() throws {
        let v1 = #"""
        {"version":1,"app_version":"0.9.2.1","settings":{"theme":"dark"},"connections":{"active_id":"c","connections":[
         {"id":"c","name":"Alt","active_protocol":"wireguard","created_at":"2026-04-19T10:00:00Z","last_connected":"0001-01-01T00:00:00Z","is_favorite":false,
          "protocols":[{"protocol":"openvpn","config_content":"client","filename":"a.ovpn","server_address":"","local_address":"","added_at":""},
                       {"protocol":"wireguard","config_content":"[Interface]\nJc = 4\n","filename":"a.conf","server_address":"","local_address":"","added_at":""}]}]}}
        """#
        let p = try JSONDecoder().decode(BackupManager.Payload.self,
                                         from: BackupManager.normalizeDesktopPayload(Data(v1.utf8)))
        let c = try XCTUnwrap(p.connections.connections.first)
        XCTAssertEqual(c.protocols.map(\.protocol), [.openvpn, .amneziawg])
        XCTAssertEqual(c.resolvedActiveConfig()?.protocol, .amneziawg)
        XCTAssertNil(c.lastConnectedAt)
        XCTAssertNil(p.pools)
        XCTAssertTrue(p.networkRules.isEmpty)
    }

    func testDesktopBackupWrongPassphrase() {
        XCTAssertThrowsError(try BackupManager.decrypt(Data(Self.desktopBackup.utf8), password: "falsch")) {
            guard case BackupManager.BackupError.decryptFailed = $0 else { return XCTFail("\($0)") }
        }
    }

    func testUnknownKDFIsRejected() {
        for kdf in ["argon2id/3", "pbkdf2-sha256/0", "pbkdf2-sha256/99999999", "pbkdf2-sha256"] {
            let json = Self.desktopBackup.replacingOccurrences(of: "pbkdf2-sha256/600000", with: kdf)
            XCTAssertThrowsError(try BackupManager.decrypt(Data(json.utf8), password: "x"), kdf) {
                guard case BackupManager.BackupError.malformed = $0 else { return XCTFail("\($0)") }
            }
        }
    }

    func testBothPBKDF2VersionsAgree() {
        let salt = Array("salz-0123456789".utf8)
        XCTAssertEqual(PBKDF2.deriveSHA256(password: "pässwort", salt: salt, iterations: 1000, keyLength: 32),
                       PBKDF2.deriveInSwift(password: "pässwort", salt: salt, iterations: 1000, keyLength: 32))
    }

    private func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }
}
