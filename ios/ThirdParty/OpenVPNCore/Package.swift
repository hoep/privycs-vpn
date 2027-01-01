// swift-tools-version: 5.10
import PackageDescription

// The OpenVPN 3 client core with our C interface (Sources/), built by
// ios/Scripts/build-openvpn-xcframework.sh into OpenVPNCore.xcframework next to
// this manifest. The xcframework is gitignored and rebuilt in CI before
// xcodebuild. Linked by the packet tunnel extensions only.
let package = Package(
    name: "OpenVPNCore",
    platforms: [.iOS(.v15), .macOS(.v14), .tvOS(.v17)],
    products: [
        .library(name: "OpenVPNCore", targets: ["OpenVPNCore"]),
    ],
    targets: [
        .binaryTarget(name: "OpenVPNCore", path: "OpenVPNCore.xcframework"),
    ]
)
