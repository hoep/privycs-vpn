import SwiftUI

/// Top-level container for the 5 screens (Connect / Configs / Add / Settings /
/// Help). Adaptive:
///   • compact width (iPhone)  → bottom TabView (Android bottom-nav parity)
///   • regular width (iPad)    → NavigationSplitView: the same items as a left
///     sidebar, the selected screen in the detail column.
struct RootView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var lang = LanguageManager.shared
    @Environment(\.horizontalSizeClass) private var hSize
    @State private var tab: Tab = .connect

    enum Tab: Hashable, CaseIterable {
        case connect, connections, add, settings, help

        var titleKey: LocalizedStringKey {
            switch self {
            case .connect:     return "tab.connect"
            case .connections: return "tab.configs"
            case .add:         return "tab.add"
            case .settings:    return "tab.settings"
            case .help:        return "tab.help"
            }
        }
        var systemImage: String {
            switch self {
            case .connect:     return "shield.checkered"
            case .connections: return "list.bullet"
            case .add:         return "plus.circle"
            case .settings:    return "gear"
            case .help:        return "questionmark.circle"
            }
        }
    }

    var body: some View {
        Group {
            #if os(macOS)
            // Mac App Store port: macOS turns a SwiftUI TabView's .tabItem tabs
            // into a toolbar/menu-bar ("Navigation Tab Bar") overflow instead of
            // a visible bottom bar — looks broken/empty. Use an explicit
            // content + bottom-bar VStack to keep the iPhone presentation.
            macTabView
            #else
            if hSize == .regular, #available(iOS 16, *) {
                splitView
            } else {
                // iPhone, or iPad on iOS 15 (NavigationSplitView is 16+).
                tabView
            }
            #endif
        }
        // Re-render the whole tree (incl. tab bar / sidebar) when the in-app
        // language changes so every LocalizedStringKey re-resolves via the
        // swizzled bundle — no restart needed.
        .id(lang.code)
        .sheet(item: $appState.credentialRequest) { request in
            CredentialsSheet(request: request)
                .environmentObject(appState)
                .preferredColorScheme(appState.colorScheme)
        }
        .environment(\.locale, lang.code.isEmpty
            ? Locale.autoupdatingCurrent : Locale(identifier: lang.code))
    }

    // MARK: iPhone — bottom tabs

    private var tabView: some View {
        TabView(selection: $tab) {
            ForEach(Tab.allCases, id: \.self) { t in
                screen(for: t)
                    .tabItem { Label(t.titleKey, systemImage: t.systemImage) }
                    .tag(t)
            }
        }
    }

    // MARK: macOS — content + custom visible bottom tab bar (iPhone-like)

    #if os(macOS)
    private var macTabView: some View {
        VStack(spacing: 0) {
            // MAS look-alike (one source of truth): native macOS renders a
            // default Form as gray boxed "settings" fields and Lists with mac
            // chrome — unlike iOS's grouped insets. .formStyle(.grouped) +
            // .listStyle(.inset) propagate via the environment to EVERY child
            // Form/List (across all screens + their pushed destinations), so the
            // whole app gets the iPhone-style grouped look from here. Tune in one
            // place after device verification.
            screen(for: tab)
                .formStyle(.grouped)
                .listStyle(.inset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: 0) {
                ForEach(Tab.allCases, id: \.self) { t in
                    Button {
                        tab = t
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: t.systemImage)
                                .font(.system(size: 18))
                            Text(t.titleKey)
                                .font(.system(size: 10))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .contentShape(Rectangle())
                        .foregroundStyle(tab == t ? PrivycsColor.accent : PrivycsColor.onSurfaceVariant)
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(PrivycsColor.surface)
        }
    }
    #endif

    // MARK: iPad — sidebar + detail

    @available(iOS 16, *)
    private var splitView: some View {
        NavigationSplitView {
            List(Tab.allCases, id: \.self, selection: sidebarSelection) { t in
                Label(t.titleKey, systemImage: t.systemImage)
            }
            .navigationTitle("app.title")
            #if os(iOS)
            .listStyle(.sidebar)
            #endif
        } detail: {
            screen(for: tab)
        }
    }

    /// Single-selection sidebar binding that never clears to nil (a screen is
    /// always shown in the detail column).
    private var sidebarSelection: Binding<Tab?> {
        Binding(get: { tab }, set: { if let v = $0 { tab = v } })
    }

    @ViewBuilder private func screen(for tab: Tab) -> some View {
        switch tab {
        case .connect:     ConnectionView()
        case .connections: ConnectionsView()
        case .add:         AddConnectionView()
        case .settings:    SettingsView()
        case .help:        HelpView()
        }
    }
}
