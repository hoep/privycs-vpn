#if os(macOS) && DEBUG
import AppKit
import SwiftUI
import PrivycsCore

/// Renders every Mac screen with made-up data into PNG files and quits. Started
/// by the check build with PVCS_SHOTS=<folder>, so the look of the Mac app can be
/// reviewed without a Mac. Not part of release builds; stores nothing.
@MainActor
enum ScreenshotRun {
    private static var folder: String? { ProcessInfo.processInfo.environment["PVCS_SHOTS"] }
    static var requested: Bool { folder != nil }

    static func run() async {
        guard let folder else { return }
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for (language, dark) in [("de", true), ("en", false)] {
            LanguageManager.shared.set(language)
            NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let state = sample()
            let conn = state.connections[0]
            let pool = state.pools[0]
            func nav<V: View>(_ v: V) -> AnyView { AnyView(AdaptiveNavStack { v }) }
            let screens: [(String, CGFloat, AnyView)] = [
                ("connect", 820, AnyView(RootView(tab: .connect))),
                ("configs", 820, AnyView(RootView(tab: .connections))),
                ("add", 820, AnyView(RootView(tab: .add))),
                ("settings", 2100, AnyView(RootView(tab: .settings))),
                ("help", 820, AnyView(RootView(tab: .help))),
                ("welcome", 560, AnyView(RootView(tab: .connect).environmentObject(AppState()))),
                ("backup", 620, nav(BackupView())),
                ("gateway", 520, nav(GatewaySettingsView())),
                ("rules", 760, nav(NetworkRulesView())),
                ("failover", 620, nav(ProtocolFailoverView())),
                ("pool", 1500, nav(PoolDetailView(pool: pool))),
                ("licenses", 900, nav(OssLicensesView())),
                ("sheet-rule", 560, AnyView(AddRuleSheet())),
                ("sheet-connection", 760, AnyView(EditConnectionSheet(connection: conn))),
                ("sheet-pause", 520, AnyView(ManualPauseSheet())),
                ("sheet-qr", 420, AnyView(QRScannerView { _ in })),
                ("sheet-license", 420, AnyView(LicenseKeyImportSheet())),
                // Presented as in the app: toolbar buttons sit elsewhere in a sheet.
                ("real-gateway", 760, AnyView(SheetHost { GatewayConfigSheet() })),
                ("real-protocol", 760, AnyView(SheetHost { AddProtocolSheet(connection: conn) })),
                ("real-rule", 760, AnyView(SheetHost { AddRuleSheet() })),
            ]
            for (name, height, view) in screens {
                await shoot(view.environmentObject(state)
                    .environment(\.locale, Locale(identifier: language))
                    .font(PrivycsFont.base),
                    height: height, to: "\(folder)/\(name)-\(language).png")
            }
        }
        exit(0)
    }

    private static func shoot<V: View>(_ view: V, height: CGFloat, to path: String) async {
        let size = NSSize(width: 440, height: height)
        let window = TallWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.setContentSize(size)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try? await Task.sleep(nanoseconds: 900_000_000)
        let target = window.attachedSheet ?? window
        if let frame = target.contentView?.superview,
           let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
            frame.cacheDisplay(in: frame.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        window.close()
    }

    private struct SheetHost<Content: View>: View {
        @EnvironmentObject private var state: AppState
        @Environment(\.locale) private var locale
        @ViewBuilder let content: () -> Content
        var body: some View {
            Color.clear.sheet(isPresented: .constant(true)) {
                content().environmentObject(state).environment(\.locale, locale)
            }
        }
    }

    /// Not limited to the height of the runner's small screen.
    private final class TallWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private static func sample() -> AppState {
        let state = AppState()
        func config(_ id: String, _ p: VpnProtocol) -> ProtocolConfig {
            ProtocolConfig(id: id, protocol: p, filename: "\(id).conf",
                           serverAddress: "vpn.example.com:51820", localAddress: "10.0.0.2")
        }
        state.connections = [
            SavedConnection(id: "c1", name: "Office", protocols: [
                config("a", .amneziawg), config("w", .wireguard), config("o", .openvpn), config("i", .ipsec),
            ], activeConfigID: "w"),
            SavedConnection(id: "c2", name: "Home", protocols: [config("h", .wireguard)], activeConfigID: "h"),
        ]
        state.pools = [Pool(id: "p1", name: "Europe", policy: .roundRobin, members: [
            PoolMember(id: "m1", name: "de-fra-01", config: config("m1", .wireguard), country: "DE"),
            PoolMember(id: "m2", name: "at-vie-01", config: config("m2", .wireguard), country: "AT"),
        ])]
        state.rules = [
            NetworkRule(id: "r1", matchType: .ssidExact, matchValue: "Example", action: .noVpn),
            NetworkRule(id: "r2", priority: 1, matchType: .any, action: .connection, targetId: "c1"),
        ]
        return state
    }
}
#endif
