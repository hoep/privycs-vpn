import XCTest
@testable import PrivycsCore

/// RFC 8784 PPK parsing. Deliberately covers only the pure value type:
/// `PPKKeychainStore` writes real keychain items, and a unit test must
/// not touch the host's keychain.
final class PPKMaterialTests: XCTestCase {

    /// 256-bit secret, the length the gateway emits for a pq_safe
    /// interface.
    private let hex32 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

    // MARK: - absent PPK

    func testNoPPKFieldsMeansNoMaterial() throws {
        XCTAssertNil(try PPKMaterial.parse(identifier: nil, hexSecret: nil))
    }

    func testEmptyPPKFieldsMeanNoMaterial() throws {
        XCTAssertNil(try PPKMaterial.parse(identifier: "", hexSecret: ""))
        XCTAssertNil(try PPKMaterial.parse(identifier: "   ", hexSecret: "\n"))
    }

    // MARK: - the 0x prefix (the agent adds it when missing, so both occur)

    func testHexWithoutPrefix() throws {
        let m = try PPKMaterial.parse(identifier: "ppk-0123456789abcdef01234567", hexSecret: hex32)
        XCTAssertEqual(m?.identifier, "ppk-0123456789abcdef01234567")
        XCTAssertEqual(m?.secret.count, 32)
        XCTAssertEqual(m?.secret.first, 0x01)
        XCTAssertEqual(m?.secret.last, 0xef)
    }

    func testHexWithPrefixDecodesToTheSameBytes() throws {
        let plain = try PPKMaterial.parse(identifier: "ppk-a", hexSecret: hex32)
        let prefixed = try PPKMaterial.parse(identifier: "ppk-a", hexSecret: "0x" + hex32)
        XCTAssertEqual(plain?.secret, prefixed?.secret)
    }

    func testUppercaseHexPrefixAlsoWorks() throws {
        let plain = try PPKMaterial.parse(identifier: "ppk-a", hexSecret: hex32)
        let prefixed = try PPKMaterial.parse(identifier: "ppk-a", hexSecret: "0X" + hex32)
        XCTAssertEqual(plain?.secret, prefixed?.secret)
    }

    func testUppercaseHexDigitsDecodeToTheSameBytes() throws {
        let lower = try PPKMaterial.parse(identifier: "ppk-a", hexSecret: "deadbeef")
        let upper = try PPKMaterial.parse(identifier: "ppk-a", hexSecret: "DEADBEEF")
        XCTAssertEqual(lower?.secret, upper?.secret)
        XCTAssertEqual(Array(lower!.secret), [0xde, 0xad, 0xbe, 0xef])
    }

    func testSurroundingWhitespaceIsTolerated() throws {
        let m = try PPKMaterial.parse(identifier: "  ppk-a  ", hexSecret: "  0x" + hex32 + "\n")
        XCTAssertEqual(m?.identifier, "ppk-a")
        XCTAssertEqual(m?.secret.count, 32)
    }

    // MARK: - invalid hex must be an error, never a silent drop

    func testNonHexCharacterIsRejected() {
        XCTAssertThrowsError(try PPKMaterial.parse(identifier: "ppk-a", hexSecret: "00zz")) {
            XCTAssertEqual($0 as? PPKError, .invalidSecretEncoding)
        }
    }

    func testOddLengthIsRejected() {
        XCTAssertThrowsError(try PPKMaterial.parse(identifier: "ppk-a", hexSecret: "abc")) {
            XCTAssertEqual($0 as? PPKError, .invalidSecretEncoding)
        }
    }

    func testPrefixOnlyIsRejected() {
        XCTAssertThrowsError(try PPKMaterial.parse(identifier: "ppk-a", hexSecret: "0x")) {
            XCTAssertEqual($0 as? PPKError, .invalidSecretEncoding)
        }
    }

    func testInnerWhitespaceIsRejected() {
        // Trimming the ends is a tolerance; a space inside the secret
        // means the profile is wrong, not merely untidy.
        XCTAssertThrowsError(try PPKMaterial.parse(identifier: "ppk-a", hexSecret: "dead beef")) {
            XCTAssertEqual($0 as? PPKError, .invalidSecretEncoding)
        }
    }

    func testSignCharacterIsRejected() {
        // UInt8(_:radix:) would happily read "+1" as 1 — this is the
        // reason the decoder validates ASCII nibbles itself.
        XCTAssertThrowsError(try PPKMaterial.parse(identifier: "ppk-a", hexSecret: "+1+1")) {
            XCTAssertEqual($0 as? PPKError, .invalidSecretEncoding)
        }
    }

    func testFullwidthDigitsAreRejected() {
        // Character.isHexDigit answers true for these; the decoder
        // must not, or the key would silently become different bytes.
        XCTAssertThrowsError(try PPKMaterial.parse(identifier: "ppk-a", hexSecret: "１２３４")) {
            XCTAssertEqual($0 as? PPKError, .invalidSecretEncoding)
        }
    }

    // MARK: - half-filled pairs

    func testIdentifierWithoutSecretIsRejected() {
        XCTAssertThrowsError(try PPKMaterial.parse(identifier: "ppk-a", hexSecret: nil)) {
            XCTAssertEqual($0 as? PPKError, .missingSecret)
        }
    }

    func testSecretWithoutIdentifierIsRejected() {
        XCTAssertThrowsError(try PPKMaterial.parse(identifier: nil, hexSecret: hex32)) {
            XCTAssertEqual($0 as? PPKError, .missingIdentifier)
        }
    }

    // MARK: - the profile accessor

    func testProfileWithoutPPKYieldsNil() throws {
        let profile = try SswanProfile.parse(Self.profileJSON(ppk: nil))
        XCTAssertNil(try profile.ppkMaterial())
    }

    func testProfileWithPPKYieldsMaterial() throws {
        let profile = try SswanProfile.parse(
            Self.profileJSON(ppk: (id: "ppk-0123456789abcdef01234567", psk: "0x" + hex32)))
        let m = try profile.ppkMaterial()
        XCTAssertEqual(m?.identifier, "ppk-0123456789abcdef01234567")
        XCTAssertEqual(m?.secret.count, 32)
    }

    /// The gateway writes the PPK inside `local`. This is the
    /// regression guard for the bug fixed in v1.1.5.127: the model
    /// declared the keys at the top level only, so a real profile's
    /// PPK was never seen at all.
    func testPPKIsReadFromTheLocalBlockWhereTheGatewayWritesIt() throws {
        let raw = """
        {
          "uuid": "11111111-1111-1111-1111-111111111111",
          "name": "pq", "type": "ikev2-cert",
          "remote": { "addr": "vpn.example.com" },
          "local": { "id": "c", "ppk_id": "ppk-local", "ppk_psk": "deadbeef" }
        }
        """
        let m = try SswanProfile.parse(raw).ppkMaterial()
        XCTAssertEqual(m?.identifier, "ppk-local")
    }

    func testTopLevelPPKStillWorksAsFallback() throws {
        let raw = """
        {
          "uuid": "11111111-1111-1111-1111-111111111111",
          "name": "pq", "type": "ikev2-cert",
          "remote": { "addr": "vpn.example.com" },
          "local": { "id": "c" },
          "ppk_id": "ppk-toplevel", "ppk_psk": "deadbeef"
        }
        """
        let m = try SswanProfile.parse(raw).ppkMaterial()
        XCTAssertEqual(m?.identifier, "ppk-toplevel")
    }

    func testLocalBlockWinsOverTopLevel() throws {
        let raw = """
        {
          "uuid": "11111111-1111-1111-1111-111111111111",
          "name": "pq", "type": "ikev2-cert",
          "remote": { "addr": "vpn.example.com" },
          "local": { "id": "c", "ppk_id": "ppk-local", "ppk_psk": "aabb" },
          "ppk_id": "ppk-toplevel", "ppk_psk": "ccdd"
        }
        """
        let m = try SswanProfile.parse(raw).ppkMaterial()
        XCTAssertEqual(m?.identifier, "ppk-local")
        XCTAssertEqual(Array(m!.secret), [0xaa, 0xbb])
    }

    func testProfileWithBrokenPPKThrowsRatherThanConnectingWithout() throws {
        let profile = try SswanProfile.parse(
            Self.profileJSON(ppk: (id: "ppk-a", psk: "not-hex")))
        XCTAssertThrowsError(try profile.ppkMaterial()) {
            XCTAssertEqual($0 as? PPKError, .invalidSecretEncoding)
        }
    }

    // MARK: - helpers

    private static func profileJSON(ppk: (id: String, psk: String)?) -> String {
        var local = "\"id\": \"client@privycs\""
        if let ppk {
            local += ", \"ppk_id\": \"\(ppk.id)\", \"ppk_psk\": \"\(ppk.psk)\""
        }
        return """
        {
          "uuid": "11111111-1111-1111-1111-111111111111",
          "name": "pq",
          "type": "ikev2-cert",
          "remote": { "addr": "vpn.example.com" },
          "local": { \(local) }
        }
        """
    }
}
