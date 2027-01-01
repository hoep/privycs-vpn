import SwiftUI
import PrivycsCore

/// Open-source license credits — port of Android's OssLicensesScreen.
/// The list and the texts are in PrivycsCore (`OpenSourceComponent`).
struct OssLicensesView: View {
    var body: some View {
        CardList {
            Section {
                row(.privycs)
            } footer: {
                Text("Privycs VPN is licensed under GPL-3.0, with an additional permission for the App Store. Select an entry for its license text and source code.")
            }

            Section("Bundled components") {
                ForEach(OpenSourceComponent.all) { row($0) }
            }

            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("IP to Country Lite by db-ip.com (CC BY 4.0)")
                        .font(PrivycsFont.ui(13))
                    Link("db-ip.com/db/lite.php", destination: URL(string: "https://db-ip.com/db/lite.php")!)
                        .pvcsLink()
                        .font(PrivycsFont.ui(12))
                    Link("creativecommons.org/licenses/by/4.0", destination: URL(string: "https://creativecommons.org/licenses/by/4.0/")!)
                        .pvcsLink()
                        .font(PrivycsFont.ui(12))
                }
                .padding(.vertical, 2)
            } header: {
                Text("Geolocation data")
            } footer: {
                Text("The bundled IP→country database (country.mmdb) resolves server locations to flags entirely on-device. No IP is sent anywhere.")
            }
        }
        .navigationTitle(loc("Open Source Licenses"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ c: OpenSourceComponent) -> some View {
        NavigationLink { OssLicenseTextView(component: c) } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: c.name).font(PrivycsFont.ui(15, .semibold))
                Text(verbatim: c.license).font(PrivycsFont.ui(12)).foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        }
    }
}

/// Source code address and licence text of one component.
private struct OssLicenseTextView: View {
    let component: OpenSourceComponent
    @State private var paragraphs: [String] = []

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if let url = component.sourceURL {
                    Text("Source code").font(PrivycsFont.ui(13, .semibold))
                    Link(component.source, destination: url)
                        .pvcsLink()
                        .font(PrivycsFont.ui(13))
                        .padding(.bottom, 8)
                }
                ForEach(paragraphs.indices, id: \.self) { i in
                    Text(verbatim: paragraphs[i])
                        .font(PrivycsFont.ui(12))
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .navigationTitle(component.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { paragraphs = component.paragraphs }
    }
}
