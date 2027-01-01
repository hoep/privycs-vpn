import XCTest
@testable import PrivycsCore

final class UpdateManifestTests: XCTestCase {
    /// Made by the Go code that signs the real manifest, with a test key.
    private let key = "ea4a6c63e29c520abef5507b132ec5f9954776aebebe7b92421eea691446d22c"
    private let raw = Data(#"{"payload":"eyJzY2hlbWEiOjEsImlzc3VlZF9hdCI6IjIwMjctMDEtMDFUMDA6MDA6MDBaIiwicGxhdGZvcm1zIjp7ImFuZHJvaWQiOnsidmVyc2lvbiI6IjEuMS43LjEwIiwidXJsIjoiaHR0cHM6Ly9wbGF5Lmdvb2dsZS5jb20vc3RvcmUvYXBwcy9kZXRhaWxzP2lkPXgifSwiaW9zIjp7InZlcnNpb24iOiIxLjEuNy4xMCIsInVybCI6Imh0dHBzOi8vYXBwcy5hcHBsZS5jb20vYXBwL2lkMSJ9LCJtYWNvcy1zdG9yZSI6eyJ2ZXJzaW9uIjoiMS4xLjcuMTAiLCJ1cmwiOiJodHRwczovL2V4YW1wbGUuY29tL290aGVyIn19fQ==","signature":"P0bKCCYr354OLzLYOIwm8D0uvCKgO1te6TjzcLwzxmO8tv/pWP+R2mC4TMvZgrYKJ6p/p/CnbU6A6eVEiUijBg=="}"#.utf8)

    func testNewerVersionIsOffered() throws {
        let manifest = try XCTUnwrap(UpdateManifest(raw, publicKeyHex: key))
        XCTAssertEqual(manifest.newer(platform: "ios", than: "1.1.7.9")?.version, "1.1.7.10")
        for current in ["1.1.7.10", "1.1.8", "2.0", "dev", ""] {
            XCTAssertNil(manifest.newer(platform: "ios", than: current), current)
        }
        XCTAssertNil(manifest.newer(platform: "tvos", than: "1.0.0"), "no entry, no hint")
        XCTAssertNil(manifest.newer(platform: "macos-store", than: "1.0.0"), "not an App Store address")
    }

    func testOnlyOurSignatureCounts() {
        XCTAssertNil(UpdateManifest(raw), "signed with the test key, not with ours")
        XCTAssertNil(UpdateManifest(Data("<!doctype html>".utf8), publicKeyHex: key))
        XCTAssertNotNil(LicenseVerifier.hexToBytes(UpdateManifest.publicKeyHex))
    }
}
