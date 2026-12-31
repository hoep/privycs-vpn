import XCTest
@testable import PrivycsCore

final class OvpnCredentialsTests: XCTestCase {
    private let profile = "client\r\nremote vpn.example.com 1194\r\n# auth-user-pass in a comment\r\n"
        + "auth-user-pass\r\n<ca>\r\nauth-user-pass\r\n</ca>\r\n"

    func testRoundTrip() {
        let bare = OvpnCredentials.split(profile).bare
        for pass in ["secret", "", " sp ace \"q\" \\ #;ü "] {
            let saved = OvpnCredentials.with(profile, user: "user@example.com", pass: pass)
            let s = OvpnCredentials.split(saved)
            XCTAssertEqual(s.auth.user, "user@example.com")
            XCTAssertEqual(s.auth.pass, pass)
            XCTAssertFalse(s.auth.missing)
            XCTAssertEqual(s.bare, bare)
            XCTAssertFalse(OvpnCredentials.with(saved, user: "other", pass: "x").contains("user@example.com"))
            XCTAssertEqual(OvpnCredentials.with(saved, user: "", pass: ""), bare)
        }
        XCTAssertTrue(OvpnCredentials.split(profile).auth.missing)
        XCTAssertTrue(OvpnCredentials.split("client\nauth-user-pass login.txt\n").auth.missing)
    }

    func testCertificateProfilesAreLeftAlone() {
        let cert = "client\n<ca>\nauth-user-pass\n</ca>\n#auth-user-pass\nauth-user-pass-verify x\n<cert>\nx\n</cert>\n"
        XCTAssertEqual(OvpnCredentials.split(cert).bare, cert)
        XCTAssertFalse(OvpnCredentials.split(cert).auth.needed)
        XCTAssertEqual(OvpnCredentials.with(cert, user: "u", pass: "p"), cert)
        XCTAssertTrue(OvpnCredentials.hasClientCert(cert))
        XCTAssertFalse(OvpnCredentials.hasClientCert(profile))
    }

    func testNewVersionKeepsThem() {
        let saved = OvpnCredentials.with(profile, user: "u", pass: "p")
        XCTAssertTrue(OvpnCredentials.same(saved, profile))
        XCTAssertFalse(OvpnCredentials.same(saved, profile + "verb 3\n"))
        XCTAssertEqual(OvpnCredentials.split(OvpnCredentials.keep(saved, in: profile + "verb 3\n")).auth.pass, "p")
        XCTAssertEqual(OvpnCredentials.keep(saved, in: "client\n"), "client\n")
    }

    func testProblemSurvivesTheWayToTheApp() {
        let p = OvpnCredentials.Problem(rejected: true, connectionID: "pool:a", configID: "b")
        XCTAssertEqual(OvpnCredentials.problem(fromError: "Native tunnel fault: " + OvpnCredentials.errorText(p)), p)
        XCTAssertNil(OvpnCredentials.problem(fromError: "timeout"))
        XCTAssertTrue(OvpnCredentials.valid(user: "u", pass: ""))
        XCTAssertFalse(OvpnCredentials.valid(user: "u", pass: "a\r\nb"))
    }
}
