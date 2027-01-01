import PrivycsCore
import SwiftUI

/// Looks once a day, while the app is open, whether the App Store has a newer
/// version. Sends nothing but the request itself.
@MainActor
final class UpdateHint: ObservableObject {
    static let shared = UpdateHint()
    static let disabledKey = "updateCheckDisabled"

    @Published private(set) var release: UpdateManifest.Release?
    /// "Later" hides one version; the next one is announced again.
    @Published private(set) var postponed = UserDefaults.standard.string(forKey: "updatePostponed") ?? ""

    private let manifestKey = "updateManifest"
    private let checkedKey = "updateCheckedAt"
    private var busy = false

    #if os(macOS)
    private let platform = "macos-store"
    #else
    private let platform = "ios"
    #endif
    private var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    func checkIfDue() async {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.disabledKey) else { release = nil; return }
        if let known = defaults.data(forKey: manifestKey) { apply(known) }
        let last = defaults.object(forKey: checkedKey) as? Date ?? .distantPast
        guard !busy, last > Date() || Date().timeIntervalSince(last) > 24 * 3600 else { return }
        busy = true
        defer { busy = false }

        var request = URLRequest(url: UpdateManifest.address, timeoutInterval: 20)
        // The defaults would name the app version, the system and the language.
        request.setValue("PrivycsVPN", forHTTPHeaderField: "User-Agent")
        request.setValue("*", forHTTPHeaderField: "Accept-Language")
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              UpdateManifest(data) != nil
        else { return }
        defaults.set(data, forKey: manifestKey)
        defaults.set(Date(), forKey: checkedKey)
        apply(data)
    }

    private func apply(_ data: Data) {
        release = UpdateManifest(data)?.newer(platform: platform, than: version)
    }

    func postpone() {
        postponed = release?.version ?? ""
        UserDefaults.standard.set(postponed, forKey: "updatePostponed")
    }
}

/// Above the connect button while a newer version is in the store.
struct UpdateHintCard: View {
    @ObservedObject private var hint = UpdateHint.shared
    @Environment(\.openURL) private var openURL

    var body: some View {
        if let release = hint.release, release.version != hint.postponed {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(format: loc("Version %@ is available"), release.version))
                    .font(.subheadline.weight(.semibold))
                HStack {
                    Button(loc("Open App Store")) {
                        if let url = URL(string: release.url) { openURL(url) }
                    }
                    .buttonStyle(.borderedProminent)
                    Button(loc("Later")) { hint.postpone() }
                        .buttonStyle(.borderless)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

/// Settings > About: the same hint without "Later", and the off switch.
struct UpdateSettingsRows: View {
    @ObservedObject private var hint = UpdateHint.shared
    @AppStorage(UpdateHint.disabledKey) private var disabled = false

    var body: some View {
        if let release = hint.release, let url = URL(string: release.url) {
            Link(String(format: loc("Version %@ is available"), release.version), destination: url)
                .pvcsLink()
        }
        VStack(alignment: .leading, spacing: 4) {
            Toggle(loc("Check for updates daily"), isOn: Binding(get: { !disabled }, set: { disabled = !$0 }))
            Text(loc("Asks www.privycs.com once a day which version is current. Nothing about you or your device is sent along."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onChange(of: disabled) { _ in Task { await hint.checkIfDue() } }
    }
}
