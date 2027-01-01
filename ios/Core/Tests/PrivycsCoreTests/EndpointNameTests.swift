import XCTest
@testable import PrivycsCore

final class EndpointNameTests: XCTestCase {
    func test_openVPN() {
        let rest = " via /UDP on tun/10.8.0.2/ gw=[10.8.0.1/] mtu=1500"
        XCTAssertEqual(EndpointName.fromOpenVPN(connected: "vpn.example.com:1194 (192.0.2.1)" + rest), "vpn.example.com:1194")
        XCTAssertEqual(EndpointName.fromOpenVPN(connected: "me@example.org@vpn.example.com:443 (192.0.2.1)" + rest), "vpn.example.com:443")
        XCTAssertEqual(EndpointName.fromOpenVPN(connected: "a (b)@vpn.example.com:443 (2001:db8::1)" + rest), "vpn.example.com:443")
        XCTAssertNil(EndpointName.fromOpenVPN(connected: ""))
    }

    func test_ipsec() {
        XCTAssertEqual(EndpointName.ipsec(address: "192.0.2.1", identity: "vpn.example.com"), "vpn.example.com")
        XCTAssertEqual(EndpointName.ipsec(address: "2001:db8::1", identity: "vpn.example.com"), "vpn.example.com")
        XCTAssertEqual(EndpointName.ipsec(address: "a.example.com", identity: "b.example.com"), "a.example.com")
        for other in [nil, "", "192.0.2.9", "CN=vpn.example.com", "me@example.com", "gateway"] {
            XCTAssertEqual(EndpointName.ipsec(address: "192.0.2.1", identity: other), "192.0.2.1")
        }
    }
}
