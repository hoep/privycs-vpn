import Foundation
import Crypto

/// The signed list of current versions at www.privycs.com. Written by
/// `publish-updates.sh`, format in `desktop/internal/update/update.go`.
/// The Apple apps only learn from it that the store has a newer version.
public struct UpdateManifest: Equatable, Sendable {
    public struct Release: Codable, Equatable, Sendable {
        public let version: String
        public let url: String
    }

    public static let address = URL(string: "https://www.privycs.com/updates/manifest.json")!

    /// Same key as `desktop/update_key.go`. Not secret.
    public static let publicKeyHex = "0418b8706b7117bad087bc90ee6d3e33bf8f3c6cb110cd13b70f9ab2086a2a7e"

    private static let context = Data("privycs-vpn-update-v1\n".utf8)
    private static let maxBytes = 64 * 1024

    public let platforms: [String: Release]

    private struct Envelope: Decodable { let payload: Data; let signature: Data }
    private struct Payload: Decodable { let schema: Int; let platforms: [String: Release] }

    /// Nil unless the signature is ours.
    public init?(_ raw: Data, publicKeyHex: String = UpdateManifest.publicKeyHex) {
        guard raw.count <= Self.maxBytes,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: raw),
              let keyBytes = LicenseVerifier.hexToBytes(publicKeyHex),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyBytes),
              key.isValidSignature(envelope.signature, for: Self.context + envelope.payload),
              let payload = try? JSONDecoder().decode(Payload.self, from: envelope.payload),
              payload.schema == 1
        else { return nil }
        platforms = payload.platforms
    }

    /// The release for `platform` if it is newer than `current` and leads to
    /// the App Store.
    public func newer(platform: String, than current: String) -> Release? {
        guard let release = platforms[platform],
              let offered = Self.numbers(release.version), let own = Self.numbers(current),
              own.lexicographicallyPrecedes(offered),
              let url = URL(string: release.url), url.scheme == "https", url.host == "apps.apple.com"
        else { return nil }
        return release
    }

    /// "1.1.7" and "1.1.7.0" are the same version.
    private static func numbers(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard (2...6).contains(parts.count), parts.allSatisfy({ ($0 ?? -1) >= 0 }) else { return nil }
        let known = parts.compactMap { $0 }
        return known + Array(repeating: 0, count: 6 - known.count)
    }
}
