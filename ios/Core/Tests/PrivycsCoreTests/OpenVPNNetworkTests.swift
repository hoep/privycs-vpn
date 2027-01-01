import XCTest
@testable import PrivycsCore

final class OpenVPNNetworkTests: XCTestCase {
    private func network(_ changes: [String: Any] = [:]) throws -> OpenVPNNetwork {
        var all: [String: Any] = [
            "remote": "192.0.2.1", "addresses": [["address": "10.8.0.2", "prefix": 24, "ipv6": false, "gateway": "10.8.0.1"]],
            "routes": [["address": "10.1.0.0", "prefix": 16, "ipv6": false, "gateway": ""],
                       ["address": "10.8.0.0", "prefix": 24, "ipv6": false, "gateway": ""]],
            "excludedRoutes": [], "defaultRoute4": false, "defaultRoute6": false, "block4": false, "block6": false,
            "dns": [], "searchDomains": [], "splitDomains": [], "mtu": 0, "proxyBypass": [],
        ]
        all.merge(changes) { $1 }
        return try OpenVPNNetwork(json: String(decoding: JSONSerialization.data(withJSONObject: all), as: UTF8.self))
    }
    private let v6: [String: Any] = ["addresses": [["address": "fd00:8::1:2", "prefix": 60, "ipv6": true, "gateway": ""]]]

    func test_splitTunnelHasItsOwnNetworkOnce() throws {
        XCTAssertEqual(try network().included(ipv6: false), [.init("10.8.0.0", 24), .init("10.1.0.0", 16)])
        XCTAssertEqual(try network().included(ipv6: true), [])
        XCTAssertEqual(try network(v6).included(ipv6: true), [.init("fd00:8::", 60, ipv6: true)])
    }

    func test_fullTunnel() throws {
        XCTAssertEqual(try network(["defaultRoute4": true]).included(ipv6: false), [.init("0.0.0.0", 0)])
    }

    func test_masks() {
        XCTAssertEqual([0, 1, 20, 30, 32].map { OpenVPNNetwork.Address("10.0.0.1", $0).mask },
                       ["0.0.0.0", "128.0.0.0", "255.255.240.0", "255.255.255.252", "255.255.255.255"])
        XCTAssertEqual(OpenVPNNetwork.Address("10.8.7.6", 30).network.address, "10.8.7.4")
    }

    func test_blocksIPv6OnlyWhenItWouldLeak() throws {
        XCTAssertTrue(try network(["defaultRoute4": true]).mustBlock(ipv6: true, killSwitch: true))
        XCTAssertFalse(try network(["defaultRoute4": true]).mustBlock(ipv6: true, killSwitch: false))
        XCTAssertFalse(try network().mustBlock(ipv6: true, killSwitch: true))
        XCTAssertTrue(try network(["block6": true]).mustBlock(ipv6: true, killSwitch: false))
        XCTAssertFalse(try network(v6.merging(["block6": true]) { $1 }).mustBlock(ipv6: true, killSwitch: true))
    }

    func test_faults() {
        XCTAssertEqual(OpenVPNFault(event: "AUTH_FAILED", info: "Data channel cipher negotiation failed (no shared cipher)"), .weakCipher)
        XCTAssertNil(OpenVPNFault(event: "AUTH_FAILED", info: ""))
        XCTAssertEqual(OpenVPNFault(event: "CERT_VERIFY_FAIL", info: "certificate verify failed [EE certificate key too weak at depth 0]"), .weakCertificate)
        XCTAssertEqual(OpenVPNFault(event: "CERT_VERIFY_FAIL", info: "self-signed certificate in certificate chain"), .untrustedServer)
        XCTAssertEqual(OpenVPNFault(fromError: "Native tunnel fault: " + OpenVPNFault.weakCipher.errorText), .weakCipher)
        XCTAssertNil(OpenVPNFault(fromError: "something else"))
    }
}
