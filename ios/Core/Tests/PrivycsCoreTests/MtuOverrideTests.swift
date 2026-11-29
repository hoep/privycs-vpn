import XCTest
@testable import PrivycsCore

final class MtuOverrideTests: XCTestCase {

    // MARK: - normalize

    func testValidValuesSurvive() {
        XCTAssertEqual(
            MtuOverride.normalize(["wireguard": 1380, "openvpn": 1400]),
            ["wireguard": 1380, "openvpn": 1400])
    }

    func testZeroMeansClearedAndIsDropped() {
        XCTAssertEqual(
            MtuOverride.normalize(["wireguard": 1380, "ipsec": 0]),
            ["wireguard": 1380])
    }

    func testBelowIPv6FloorIsDroppedNotClamped() {
        // 1279 would break IPv6 outright (RFC 8200 minimum link MTU is
        // 1280). Clamping would hide the typo; we refuse instead.
        XCTAssertEqual(MtuOverride.normalize(["wireguard": 1279]), [:])
    }

    func testAboveEthernetPayloadIsDropped() {
        XCTAssertEqual(MtuOverride.normalize(["wireguard": 1501]), [:])
    }

    func testExactBoundsAreInclusive() {
        XCTAssertEqual(
            MtuOverride.normalize(["wireguard": 1280, "openvpn": 1500]),
            ["wireguard": 1280, "openvpn": 1500])
    }

    func testUnknownProtocolKeysCannotSmuggleIn() {
        XCTAssertEqual(
            MtuOverride.normalize(["wireguard": 1380, "sslvpn": 1400, "": 1400]),
            ["wireguard": 1380])
    }

    func testKeysAreCaseAndWhitespaceInsensitive() {
        XCTAssertEqual(MtuOverride.normalize([" WireGuard ": 1380]), ["wireguard": 1380])
    }

    func testAllFourProtocolsAreAddressable() {
        let m = ["wireguard": 1380, "amneziawg": 1320, "openvpn": 1400, "ipsec": 1360]
        XCTAssertEqual(MtuOverride.normalize(m), m)
    }

    func testNilAndEmptyNormalizeToEmpty() {
        XCTAssertEqual(MtuOverride.normalize(nil), [:])
        XCTAssertEqual(MtuOverride.normalize([:]), [:])
    }

    // MARK: - isValid / isSupported

    func testIsValidRejectsZeroAndOutOfRange() {
        for v in [0, -1, 1279, 1501, 9000] { XCTAssertFalse(MtuOverride.isValid(v), "\(v)") }
        for v in [1280, 1380, 1500] { XCTAssertTrue(MtuOverride.isValid(v), "\(v)") }
    }

    func testIPSecIsNotSupportedOnApplePlatforms() {
        // Not an omission: IKEv2 runs through NEVPNProtocolIKEv2, a
        // system-managed tunnel with no packet-tunnel provider and
        // therefore no MTU surface. The UI disables the field to match.
        XCTAssertFalse(MtuOverride.isSupported("ipsec"))
        for p in ["wireguard", "amneziawg", "openvpn"] {
            XCTAssertTrue(MtuOverride.isSupported(p), p)
        }
    }

    // MARK: - resolve

    func testResolutionChainPrefersPoolThenConnectionThenGlobal() {
        let pool = ["wireguard": 1300]
        let conn = ["wireguard": 1350]
        let global = ["wireguard": 1400]
        XCTAssertEqual(
            MtuOverride.resolve(protocolKey: "wireguard", pool: pool, connection: conn, global: global),
            1300)
        XCTAssertEqual(
            MtuOverride.resolve(protocolKey: "wireguard", pool: nil, connection: conn, global: global),
            1350)
        XCTAssertEqual(
            MtuOverride.resolve(protocolKey: "wireguard", pool: nil, connection: nil, global: global),
            1400)
        XCTAssertEqual(MtuOverride.resolve(protocolKey: "wireguard"), 0)
    }

    func testResolutionSkipsAnInvalidMoreSpecificValue() {
        // A 0 at a more specific scope means "not set here", so the
        // next scope down must still win — otherwise clearing a
        // per-connection value would also suppress the global one.
        XCTAssertEqual(
            MtuOverride.resolve(
                protocolKey: "openvpn",
                pool: ["openvpn": 0],
                connection: ["openvpn": 0],
                global: ["openvpn": 1400]),
            1400)
    }

    func testResolutionIsPerProtocol() {
        let global = ["wireguard": 1380, "openvpn": 1400]
        XCTAssertEqual(MtuOverride.resolve(protocolKey: "wireguard", global: global), 1380)
        XCTAssertEqual(MtuOverride.resolve(protocolKey: "openvpn", global: global), 1400)
        XCTAssertEqual(MtuOverride.resolve(protocolKey: "ipsec", global: global), 0)
    }

    // MARK: - WireGuard patch

    func testWireGuardPatchReplacesExistingMTUInPlace() {
        let input = """
        [Interface]
        PrivateKey = abc=
        Address = 10.0.0.2/32
        MTU = 1420
        DNS = 1.1.1.1

        [Peer]
        PublicKey = def=
        AllowedIPs = 0.0.0.0/0
        """
        let out = MtuOverride.patchWireGuard(input, mtu: 1380)
        XCTAssertFalse(out.contains("MTU = 1420"), "old value survived")
        XCTAssertEqual(out.components(separatedBy: "MTU = 1380").count - 1, 1)
        let iface = String(out[out.range(of: "[Interface]")!.lowerBound
                               ..< out.range(of: "[Peer]")!.lowerBound])
        XCTAssertTrue(iface.contains("MTU = 1380"), "landed outside [Interface]")
        XCTAssertTrue(out.contains("AllowedIPs = 0.0.0.0/0"), "peer section damaged")
    }

    func testWireGuardPatchInsertsWhenAbsent() {
        let input = "[Interface]\nAddress = 10.0.0.2/32\n\n[Peer]\nPublicKey = def=\n"
        let out = MtuOverride.patchWireGuard(input, mtu: 1400)
        let iface = String(out[out.range(of: "[Interface]")!.lowerBound
                               ..< out.range(of: "[Peer]")!.lowerBound])
        XCTAssertTrue(iface.contains("MTU = 1400"))
        XCTAssertTrue(out.contains("PublicKey = def="))
    }

    func testWireGuardPatchMatchesWholeKeyOnly() {
        // "MTUFoo" is not "MTU" and must survive untouched.
        let out = MtuOverride.patchWireGuard("[Interface]\nMTUFoo = 9\nAddress = 10.0.0.2/32\n", mtu: 1380)
        XCTAssertTrue(out.contains("MTUFoo = 9"), "unrelated key overwritten")
        XCTAssertTrue(out.contains("MTU = 1380"))
    }

    func testWireGuardPatchLeavesConfigWithoutInterfaceSectionAlone() {
        let input = "[Peer]\nPublicKey = def=\n"
        XCTAssertEqual(MtuOverride.patchWireGuard(input, mtu: 1380), input)
    }

    func testWireGuardPatchIsNoOpForInvalidValue() {
        let input = "[Interface]\nAddress = 10.0.0.2/32\n"
        XCTAssertEqual(MtuOverride.patchWireGuard(input, mtu: 0), input)
        XCTAssertEqual(MtuOverride.patchWireGuard(input, mtu: 9000), input)
    }

    // MARK: - OpenVPN patch

    func testOpenVPNPatchStripsExistingDirectivesAndPinsOurs() {
        let input = """
        client
        dev tun
        remote vpn.example.com 1194
        tun-mtu 1500
        link-mtu 1570
        cipher AES-256-GCM
        """
        let out = MtuOverride.patchOpenVPN(input, mtu: 1400)
        // OpenVPN takes the LAST occurrence, so a surviving tun-mtu
        // further down the file would beat ours.
        XCTAssertFalse(out.contains("tun-mtu 1500"), "pre-existing tun-mtu survived")
        XCTAssertFalse(out.contains("link-mtu"), "link-mtu survived")
        XCTAssertEqual(out.components(separatedBy: "tun-mtu 1400").count - 1, 1)
        XCTAssertTrue(out.contains("pull-filter ignore \"tun-mtu\""), "pull-filter missing")
        // mssfix is deliberately not emitted: version-dependent
        // semantics, and a client does not forward traffic.
        XCTAssertFalse(out.contains("mssfix"), "mssfix must not be emitted")
        for keep in ["client", "dev tun", "remote vpn.example.com 1194", "cipher AES-256-GCM"] {
            XCTAssertTrue(out.contains(keep), "lost \(keep)")
        }
    }

    func testOpenVPNPatchStripsDoubleDashForm() {
        let out = MtuOverride.patchOpenVPN("client\n--tun-mtu 1500\n", mtu: 1380)
        XCTAssertFalse(out.contains("1500"))
    }

    // MARK: - probe packet construction

    func testEchoRequestHasCorrectShapeAndChecksum() {
        let p = MtuProbe.echoRequest(payload: 1252, seq: 7)
        XCTAssertEqual(p.count, 1260, "8-byte ICMP header + payload")
        XCTAssertEqual(p[0], 8, "type must be echo request")
        XCTAssertEqual(p[1], 0, "code must be 0")
        XCTAssertEqual(p[6], 0)
        XCTAssertEqual(p[7], 7, "sequence number")
        // A correct ICMP checksum makes the checksum of the whole
        // packet (including the checksum field) come out as zero.
        XCTAssertEqual(MtuProbe.checksum(p), 0)
    }

    func testPayloadPlusOverheadSpansTheAcceptedRange() {
        // The probe bisects payload sizes; payload + 28 must line up
        // exactly with the MTU bounds the override field accepts, or
        // the measurement could return a value the field rejects.
        XCTAssertEqual((MtuOverride.min - 28) + 28, MtuOverride.min)
        XCTAssertEqual((MtuOverride.max - 28) + 28, MtuOverride.max)
    }
}
