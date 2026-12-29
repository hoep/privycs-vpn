import XCTest
@testable import PrivycsCore

/// Certificates are minted by openssl when the tests run, so no key enters the
/// repo. The PKCS#12 reader is replaced by a table: the real one belongs to the
/// system, and tests must not touch the host's keychain.
final class CertRenewerTests: XCTestCase {

    private static let day: TimeInterval = 86_400
    private static var dir = URL(fileURLWithPath: "/")
    private static var old = "", fresh = "" // OpenVPN, ending in 20 and 900 days
    private static var bundles: [String: Data] = [:] // "<p12>|<password>" → certificate

    private var old: String { Self.old }
    private var fresh: String { Self.fresh }

    override class func setUp() {
        #if os(macOS) || os(Linux)
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("certs-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try! "authorityKeyIdentifier=keyid\n".write(to: dir.appendingPathComponent("ext"), atomically: true, encoding: .utf8)
        for ca in ["ca", "other"] { // same name, different key
            openssl("req", "-x509", "-newkey", "rsa:2048", "-keyout", "\(ca).key", "-out", "\(ca).crt", "-days", "5000", "-nodes", "-subj", "/CN=Test CA")
        }
        leaf("old", 20); leaf("fresh", 900); leaf("foreign", 900, ca: "other")
        leaf("ec", 9000, ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256"])
        openssl("rsa", "-in", "fresh.key", "-traditional", "-out", "fresh-pkcs1.key")
        openssl("ec", "-in", "ec.key", "-out", "ec-sec1.key")
        old = ovpn("old", "old", "tun-mtu 1300\n")
        fresh = ovpn("fresh", "fresh", "verb 3\n")
        for (name, password) in [("old", "a"), ("fresh", "b")] {
            openssl("x509", "-in", "\(name).crt", "-outform", "DER", "-out", "\(name).der")
            bundles["\(name)|\(password)"] = try! Data(contentsOf: dir.appendingPathComponent("\(name).der"))
        }
        #endif
    }

    override class func tearDown() {
        if dir.path != "/" { try? FileManager.default.removeItem(at: dir) }
    }

    override func setUpWithError() throws {
        #if !(os(macOS) || os(Linux))
        throw XCTSkip("needs openssl, run on the Mac")
        #endif
    }

    #if os(macOS) || os(Linux)
    private static func openssl(_ args: String...) { run(args) }

    private static func run(_ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["openssl"] + args
        p.currentDirectoryURL = dir
        p.standardError = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        try! p.run()
        p.waitUntilExit()
        precondition(p.terminationStatus == 0, "openssl \(args[0]) failed")
    }

    private static func leaf(_ name: String, _ days: Int, _ key: [String] = ["-newkey", "rsa:2048"], ca: String = "ca") {
        run(["req"] + key + ["-keyout", "\(name).key", "-out", "\(name).csr", "-nodes", "-subj", "/CN=device"])
        openssl("x509", "-req", "-in", "\(name).csr", "-CA", "\(ca).crt", "-CAkey", "\(ca).key", "-CAcreateserial", "-days", "\(days)", "-extfile", "ext", "-out", "\(name).crt")
    }
    #endif

    private static func text(_ name: String) -> String {
        try! String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
    }

    private static func ovpn(_ cert: String, _ key: String, _ extra: String) -> String {
        "client\nremote vpn.example.com 1194\n\(extra)<ca>\nCA\n</ca>\n<cert>\n\(text("\(cert).crt"))</cert>\n<key>\n\(text("\(key).key"))</key>\n<tls-crypt>\nTC\n</tls-crypt>\n"
    }

    private static let p12: @Sendable (Data, String) -> Data? = { bundles["\(String(decoding: $0, as: UTF8.self))|\($1)"] }

    private func sswan(_ name: String, _ password: String, _ local: String = "") -> String {
        let p12 = Data(name.utf8).base64EncodedString()
        return #"{"uuid":"u","remote":{"addr":"vpn.example.com"},"local":{"p12":"\#(p12)","p12-password":"\#(password)"\#(local)},"mtu":1320,"unknown":[1.5,true,null]}"#
    }

    private func refused(_ proto: VpnProtocol, _ current: String, _ fetched: String) -> Bool {
        (try? CertProfile.renewed(proto, current: current, fetched: fetched, p12: Self.p12)) == nil
    }

    // MARK: - Profile text

    func testOnlyCertificateAndKeyChangeInOpenVPN() throws {
        XCTAssertEqual(try CertProfile.renewed(.openvpn, current: old, fetched: fresh), Self.ovpn("fresh", "fresh", "tun-mtu 1300\n"))
        let crlf = old.replacingOccurrences(of: "\n", with: "\r\n")
        let merged = try CertProfile.renewed(.openvpn, current: crlf, fetched: fresh)
        XCTAssertTrue(merged.contains("tun-mtu 1300\r\n"))
    }

    func testUserFieldsSurviveInIPSec() throws {
        let current = sswan("old", "a", #","ppk_id":"id1","ppk_psk":"0xabcd""#)
        let merged = try CertProfile.renewed(.ipsec, current: current, fetched: sswan("fresh", "b"), p12: Self.p12)
        let expected = sswan("fresh", "b", #","ppk_id":"id1","ppk_psk":"0xabcd""#)
        func object(_ s: String) throws -> NSDictionary { try XCTUnwrap(JSONSerialization.jsonObject(with: Data(s.utf8)) as? NSDictionary) }
        XCTAssertEqual(try object(merged), try object(expected))
    }

    func testOlderKeyFormatsAreRead() {
        for (cert, key, header) in [("fresh", "fresh-pkcs1", "RSA PRIVATE KEY"), ("ec", "ec", "PRIVATE KEY"), ("ec", "ec-sec1", "EC PRIVATE KEY")] {
            XCTAssertTrue(Self.text("\(key).key").contains("BEGIN \(header)"))
            XCTAssertNotNil(CertProfile.clientCert(.openvpn, Self.ovpn(cert, key, "")), key)
        }
    }

    func testExpiryIsReadFromBothTimeFormats() throws {
        // openssl writes dates after 2049 as GeneralizedTime, the 9000 days end in 2051.
        for (name, days) in [("old", 20.0), ("ec", 9000.0)] {
            let end = try XCTUnwrap(CertProfile.clientCert(.openvpn, Self.ovpn(name, name, ""))).notAfter
            XCTAssertEqual(end.timeIntervalSinceNow, days * Self.day, accuracy: 300, name)
        }
    }

    func testUnusableProfilesAreRefused() {
        for (name, fetched) in [
            "same": old, "empty": "", "key of another certificate": Self.ovpn("fresh", "old", ""),
            "cut off": String(fresh.prefix(fresh.count / 2)), "error page": "<html>502</html>",
            "other authority": Self.ovpn("foreign", "foreign", ""),
        ] { XCTAssertTrue(refused(.openvpn, old, fetched), name) }
        XCTAssertTrue(refused(.openvpn, fresh, old))
        XCTAssertTrue(refused(.ipsec, sswan("old", "a"), sswan("old", "a")))
        XCTAssertTrue(refused(.ipsec, sswan("old", "a"), sswan("fresh", "wrong")))
    }

    func testTheNumberAloneIsNoIdentity() {
        XCTAssertEqual(CertProfile.gatewayID("gw-openvpn-2", .openvpn), 2)
        XCTAssertNil(CertProfile.gatewayID("gw-openvpn-2", .ipsec))
        for id in ["gw-openvpn-", "gw-openvpn-02", "gw-openvpn-2x", "2"] { XCTAssertNil(CertProfile.gatewayID(id, .openvpn), id) }
    }

    func testTheExtensionTakesTheNewerCopy() {
        let merged = Self.ovpn("fresh", "fresh", "tun-mtu 1300\n")
        XCTAssertEqual(CertProfile.newest(.openvpn, system: old, stored: merged), merged)
        XCTAssertEqual(CertProfile.newest(.openvpn, system: merged, stored: old), merged)
        XCTAssertEqual(CertProfile.newest(.openvpn, system: old, stored: nil), old)
    }

    func testExpiryErrorRoundTrip() throws {
        let text = CertProfile.expiredError(Date())
        let date = try XCTUnwrap(CertProfile.expiryDate(fromError: String(text.dropFirst(CertProfile.expiredErrorPrefix.count))))
        XCTAssertTrue(Calendar(identifier: .gregorian).isDateInToday(date))
    }

    // MARK: - Renewal

    private final class World: @unchecked Sendable {
        var store: [CertRenewer.Saved]
        var pools: [(name: String, configs: [ProtocolConfig])] = []
        var calls: [String] = []
        var answers: [String: Any] = [:]
        var clock = Date()
        var access = "gw key"
        var writeWorks = true
        var locked = false
        var state: Data?
        lazy var renewer = makeRenewer()

        init(_ store: [(String, ProtocolConfig)]) {
            self.store = store.map { .init(connectionID: $0.0, connectionName: "My \($0.0)", config: $0.1) }
        }

        func makeRenewer() -> CertRenewer {
            CertRenewer(.init(
                saved: { self.locked ? nil : self.store },
                pools: { self.pools },
                replace: { item, content in
                    guard self.writeWorks, let i = self.store.firstIndex(where: {
                        $0.connectionID == item.connectionID && $0.config == item.config
                    }) else { return false }
                    var config = item.config
                    config.configContent = content
                    self.store[i] = .init(connectionID: item.connectionID, connectionName: item.connectionName, config: config)
                    return true
                },
                fetch: { proto, id in
                    self.calls.append("\(proto)-\(id)")
                    switch self.answers["\(proto)-\(id)"] {
                    case let text as String: return text
                    case let code as Int: throw CertRenewer.HTTPStatus(code: code)
                    default: throw URLError(.notConnectedToInternet)
                    }
                },
                access: { self.access },
                loadState: { self.state }, saveState: { self.state = $0 },
                log: { _ in }, now: { self.clock }, p12: CertRenewerTests.p12))
        }

        func kinds() async -> Set<String> { Set(await renewer.notices.map { "\($0.name):\($0.kind.rawValue)" }) }
    }

    private func config(_ id: String, _ proto: VpnProtocol, _ content: String) -> ProtocolConfig {
        ProtocolConfig(id: id, protocol: proto, filename: "f", nickname: "nick", configContent: content, serverAddress: "s", localAddress: "10.0.0.2", addedAt: "then")
    }

    func testRenewsEveryCopyInPlaceAndNothingElse() async throws {
        let w = World([
            ("a", config("gw-openvpn-2", .openvpn, old)), ("a", config("gw-ipsec-2", .ipsec, sswan("old", "a"))),
            ("b", config("gw-openvpn-2", .openvpn, old)), ("c", config("hand", .openvpn, old)),
            ("d", config("gw-openvpn-3", .openvpn, fresh)),
        ])
        w.answers = ["openvpn-2": fresh, "ipsec-2": sswan("fresh", "b")]
        await w.renewer.check()
        XCTAssertEqual(w.calls.sorted(), ["ipsec-2", "openvpn-2"])
        let merged = try CertProfile.renewed(.openvpn, current: old, fetched: fresh)
        XCTAssertEqual(w.store[0].config, config("gw-openvpn-2", .openvpn, merged))
        XCTAssertEqual(w.store[2].config.configContent, merged)
        XCTAssertNotEqual(w.store[1].config.configContent, sswan("old", "a"))
        XCTAssertEqual(w.store[3].config.configContent, old)
        let generation = await w.renewer.generation
        XCTAssertEqual(generation, 3)
        w.clock += 2 * Self.day
        await w.renewer.check()
        XCTAssertEqual(w.calls.count, 2, "nothing is due any more")
    }

    func testGatewayAnswersNeverCostTheProfile() async {
        let cases: [(Any, String?)] = [
            (401, "authFailed"), (403, "accessDenied"), (404, "notFound"), (500, nil),
            (old, nil), ("garbage", nil), (true, nil),
        ]
        for (answer, kind) in cases {
            let w = World([("a", config("gw-openvpn-1", .openvpn, old))])
            w.answers = ["openvpn-1": answer]
            await w.renewer.check(); await w.renewer.check()
            XCTAssertEqual(w.calls.count, 1, "\(kind ?? "-")")
            XCTAssertEqual(w.store[0].config.configContent, old)
            let kinds = await w.kinds()
            XCTAssertEqual(kinds, kind.map { ["My a:\($0)"] } ?? [])
            await w.renewer.check(connectionID: "a", force: true)
            await w.renewer.check(connectionID: "a", force: true)
            XCTAssertEqual(w.calls.count, 2, "a failed connect asks once more")
            w.clock += Self.day + 1
            await w.renewer.check()
            XCTAssertEqual(w.calls.count, 3, "next day")
        }
    }

    func testDailyLimitSurvivesRestartAndNewKeyLiftsIt() async {
        let w = World([("a", config("gw-openvpn-1", .openvpn, old))])
        w.answers = ["openvpn-1": 401]
        await w.renewer.check()
        await w.makeRenewer().check()
        XCTAssertEqual(w.calls.count, 1)
        w.access = "gw other"
        w.answers = ["openvpn-1": fresh]
        await w.renewer.checkIfDue()
        XCTAssertEqual(w.calls.count, 2)
        let kinds = await w.kinds()
        XCTAssertEqual(kinds, [])
    }

    func testOfflineIsRetriedAfterAnHourOrThroughTheTunnel() async {
        let w = World([("a", config("gw-openvpn-1", .openvpn, old)), ("b", config("gw-openvpn-9", .openvpn, old))])
        await w.renewer.check(); await w.renewer.check()
        XCTAssertEqual(w.calls.count, 1, "one request says it for all")
        await w.renewer.checkAfterConnect()
        XCTAssertEqual(w.calls.count, 2)
        w.clock += 3601
        await w.renewer.check()
        XCTAssertEqual(w.calls.count, 3)
    }

    func testFailedWriteKeepsTheOldProfile() async {
        let w = World([("a", config("gw-openvpn-1", .openvpn, old))])
        w.answers = ["openvpn-1": fresh]
        w.writeWorks = false
        await w.renewer.check()
        XCTAssertEqual(w.store[0].config.configContent, old)
        let generation = await w.renewer.generation
        XCTAssertEqual(generation, 0)
    }

    func testLockedDeviceChangesNothing() async {
        let w = World([("a", config("gw-openvpn-1", .openvpn, old))])
        w.locked = true
        await w.renewer.check()
        XCTAssertEqual(w.calls, [])
        w.locked = false
        await w.renewer.checkIfDue()
        XCTAssertEqual(w.calls, ["openvpn-1"], "a run that could not read does not count")
    }

    func testWithoutProOrGatewayOnlyTheWarningRemains() async {
        let w = World([("hand", config("x", .openvpn, old)), ("gw", config("gw-ipsec-1", .ipsec, sswan("old", "a")))])
        w.pools = [("P", [config("m1", .openvpn, fresh), config("m2", .openvpn, old)])]
        w.access = ""
        await w.renewer.check()
        var kinds = await w.kinds()
        XCTAssertEqual(kinds, [])
        w.clock += 14 * Self.day
        await w.renewer.check()
        kinds = await w.kinds()
        XCTAssertEqual(kinds, ["My hand:expiring", "My gw:expiring", "P:expiring"])
        XCTAssertNil(CertProfile.expiredSince(.openvpn, old, now: w.clock))
        w.clock += 7 * Self.day
        await w.renewer.check()
        kinds = await w.kinds()
        XCTAssertEqual(kinds, ["My hand:expired", "My gw:expired", "P:expired"])
        XCTAssertNotNil(CertProfile.expiredSince(.openvpn, old, now: w.clock))
        XCTAssertEqual(w.calls, [])
    }

    func testNoticeGoesWhenItsProfileIsReplaced() async {
        let w = World([("a", config("x", .openvpn, fresh)), ("a", config("y", .openvpn, old))])
        w.clock += 21 * Self.day
        await w.renewer.check()
        var kinds = await w.kinds()
        XCTAssertEqual(kinds, ["My a – nick:expired"])
        w.store[1] = .init(connectionID: "a", connectionName: "My a", config: config("y", .openvpn, fresh))
        await w.renewer.refreshNotices()
        kinds = await w.kinds()
        XCTAssertEqual(kinds, [])
    }
}
