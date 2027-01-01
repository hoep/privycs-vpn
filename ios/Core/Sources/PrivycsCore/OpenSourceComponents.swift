import Foundation

/// The software in the app that is not ours, with the texts its licences ask us
/// to pass on (`Resources/licenses`). Shown by the iOS, macOS and tvOS apps.
/// Keep it in line with `ios/LICENSE_NOTES.md`.
public struct OpenSourceComponent: Identifiable, Hashable, Sendable {
    public let name: String
    public let license: String
    /// Where its source code is, without `https://`.
    public let source: String
    let file: String

    public var id: String { file }
    public var sourceURL: URL? { URL(string: "https://" + source) }

    /// Licence text in paragraphs: long texts are laid out piece by piece.
    public var paragraphs: [String] {
        guard let url = Bundle.module.url(forResource: file, withExtension: "txt", subdirectory: "licenses"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .newlines) }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    public static let privycs = OpenSourceComponent(
        name: "Privycs VPN", license: "GPL-3.0", source: "github.com/hoep/privycs-vpn", file: "privycs")

    public static let all: [OpenSourceComponent] = {
        var list: [OpenSourceComponent] = [
            .init(name: "WireGuardKit", license: "MIT", source: "github.com/amnezia-vpn/amneziawg-apple", file: "wireguard-apple"),
            .init(name: "AmneziaWG", license: "MIT", source: "github.com/amnezia-vpn/amneziawg-go", file: "amneziawg-go"),
            .init(name: "Go", license: "BSD-3-Clause", source: "go.dev", file: "go"),
        ]
        #if !os(tvOS) // the Apple TV has no OpenVPN
        list += [
            .init(name: "OpenVPN 3 Core", license: "MPL-2.0", source: "github.com/OpenVPN/openvpn3/tree/release/3.11.9", file: "openvpn3"),
            .init(name: "OpenSSL", license: "Apache-2.0", source: "github.com/openssl/openssl", file: "openssl"),
            .init(name: "Asio", license: "BSL-1.0", source: "github.com/chriskohlhoff/asio", file: "asio"),
            .init(name: "LZ4", license: "BSD-2-Clause", source: "github.com/lz4/lz4", file: "lz4"),
        ]
        #endif
        list += [
            .init(name: "SwiftCrypto, SwiftASN1, BoringSSL", license: "Apache-2.0", source: "github.com/apple/swift-crypto", file: "swift-crypto"),
            .init(name: "Swift Collections", license: "Apache-2.0", source: "github.com/apple/swift-collections", file: "swift-collections"),
            .init(name: "GRDB.swift", license: "MIT", source: "github.com/groue/GRDB.swift", file: "grdb"),
            .init(name: "ZIPFoundation", license: "MIT", source: "github.com/weichsel/ZIPFoundation", file: "zipfoundation"),
            .init(name: "Sentry", license: "MIT", source: "github.com/getsentry/sentry-cocoa", file: "sentry"),
            .init(name: "Inter", license: "OFL-1.1", source: "github.com/rsms/inter", file: "inter"),
            .init(name: "Fira Code", license: "OFL-1.1", source: "github.com/tonsky/FiraCode", file: "fira-code"),
        ]
        #if os(tvOS) // the other apps have a section of their own for it
        list.append(.init(name: "IP to Country Lite by db-ip.com", license: "CC BY 4.0", source: "db-ip.com/db/lite.php", file: "db-ip"))
        #endif
        return list
    }()
}
