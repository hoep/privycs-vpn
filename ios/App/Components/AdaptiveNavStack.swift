import SwiftUI

/// `NavigationStack` on iOS/tvOS 16+, falling back to a `.stack`-styled
/// `NavigationView` on iOS 15 (where `NavigationStack` doesn't exist) so the app
/// reaches older iPads. Every call site uses navigation as a plain container —
/// there is no `path:` / `navigationDestination(for:)` anywhere in the app —
/// which is exactly what makes this a drop-in replacement.
struct AdaptiveNavStack<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        #if os(macOS)
        // macOS (14.0 floor) always has NavigationStack; the `.stack`
        // NavigationView style below is unavailable on macOS, so take the
        // modern path unconditionally.
        // The look of every Mac screen and sheet is set here once. The size is
        // for sheets: a form reports no size of its own and would collapse.
        NavigationStack { content() }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(PrivycsColor.background)
            .tint(PrivycsColor.accent)
            .font(PrivycsFont.base)
            .frame(minWidth: 380, idealWidth: 440, minHeight: 360, idealHeight: 520)
        #else
        if #available(iOS 16, tvOS 16, *) {
            NavigationStack { content() }
        } else {
            NavigationView { content() }
                .navigationViewStyle(.stack)
        }
        #endif
    }
}
