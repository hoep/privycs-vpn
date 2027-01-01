import SwiftUI
import PrivycsCore

/// Open-source components: the list on the left, source address and licence text
/// of the chosen one on the right. Menu closes it.
struct TVLicensesView: View {
    @EnvironmentObject private var state: TVAppState
    @State private var selected = OpenSourceComponent.privycs
    @State private var paragraphs: [String] = []

    var body: some View {
        HStack(alignment: .top, spacing: 40) {
            ScrollView {
                VStack(spacing: 14) {
                    ForEach([OpenSourceComponent.privycs] + OpenSourceComponent.all) { c in
                        Button { selected = c } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: c.name).font(TVFont.sans(22, .semibold))
                                    .foregroundStyle(c == selected ? TVColor.teal : TVColor.onSurface)
                                Text(verbatim: c.license).font(TVFont.mono(16)).foregroundStyle(TVColor.onSurfaceVariant)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 14).padding(.horizontal, 22)
                        }
                        .buttonStyle(.card)
                    }
                }
                .padding(20)
            }
            .frame(width: 520)
            .focusSection()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    Text(verbatim: selected.source).font(TVFont.mono(20)).foregroundStyle(TVColor.teal)
                        .focusable()
                    // The remote scrolls by moving the focus, so every paragraph takes it.
                    ForEach(paragraphs.indices, id: \.self) { i in
                        Text(verbatim: paragraphs[i]).font(TVFont.sans(19)).foregroundStyle(TVColor.onSurface)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .focusable()
                    }
                }
                .padding(20)
            }
            .id(selected)
            .focusSection()
        }
        .padding(60)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .tvScreenChrome(theme: state.settings.theme)
        .task(id: selected) { paragraphs = selected.paragraphs }
    }
}
