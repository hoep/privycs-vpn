import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

// Cross-platform compatibility shims so the shared iPhone SwiftUI views
// compile UNCHANGED on macOS (the Mac App Store port reuses the iOS views
// verbatim — see project.yml target PrivycsVPNmacOS). Each helper maps an
// iOS-only API to its macOS equivalent (or a no-op) at the call site so the
// reused views need no per-site `#if`. iOS rendering is byte-for-byte the
// same — these only add macOS behaviour, never change the iOS path.

// MARK: - Toolbar placements

extension ToolbarItemPlacement {
    /// Leading toolbar edge — Cancel / Edit. `.navigationBarLeading` is
    /// unavailable on macOS, so map to the semantic leading placement there.
    static var pvcsLeading: ToolbarItemPlacement {
        #if os(macOS)
        return .cancellationAction
        #else
        return .navigationBarLeading
        #endif
    }

    /// Trailing toolbar edge — Save / Done / primary action.
    static var pvcsTrailing: ToolbarItemPlacement {
        #if os(macOS)
        return .primaryAction
        #else
        return .navigationBarTrailing
        #endif
    }

    /// The only button of a sheet, the one that closes it.
    static var pvcsClose: ToolbarItemPlacement {
        #if os(macOS)
        return .cancellationAction
        #else
        return .navigationBarTrailing
        #endif
    }
}

// MARK: - Form fields

/// The prompt of a text field. On macOS it stays empty: the system draws prompts
/// as bright as real input there and ignores their colour and alignment, so
/// `pvcsPlaceholder` draws the text instead.
func pvcsPrompt(_ text: Text) -> Text {
    #if os(macOS)
    return Text(verbatim: "")
    #else
    return text
    #endif
}

extension View {
    /// For a text field whose title is only its placeholder. A macOS form
    /// prints the title as a label in front of the field, which squeezed the
    /// narrow MTU fields into three lines.
    @ViewBuilder func pvcsPlaceholder(_ text: Text, when empty: Bool,
                                      alignment: Alignment = .leading) -> some View {
        #if os(macOS)
        self.labelsHidden()
            .overlay(alignment: alignment) {
                if empty {
                    text.foregroundStyle(PrivycsColor.onSurfaceVariant.opacity(0.6))
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        #else
        self
        #endif
    }
}

/// Texts written for iOS that apply to the Mac as well name the right system.
func pvcsSystemName(_ s: String) -> String {
    #if os(macOS)
    return s.replacingOccurrences(of: "iOS", with: "macOS")
    #else
    return s
    #endif
}

// MARK: - Cards, rows and sheets

/// Static content in sections. On iOS a `List`; on macOS a grouped `Form`,
/// because a Mac `List` has none of the rounded cards the settings show.
struct CardList<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        #if os(macOS)
        Form { content() }
        #else
        List { content() }
        #endif
    }
}

#if os(macOS)
/// A button that is a whole row of a card, as on iOS, instead of a small grey
/// push button at the edge.
struct RowButtonStyle: ButtonStyle {
    private struct Row: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        var body: some View {
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .foregroundStyle(!enabled ? AnyShapeStyle(.tertiary)
                    : AnyShapeStyle(configuration.role == .destructive ? PrivycsColor.error : PrivycsColor.accent))
                .opacity(configuration.isPressed ? 0.5 : (hovering && enabled ? 0.8 : 1))
                .onHover { hovering = $0 }
        }
    }
    func makeBody(configuration: Configuration) -> some View { Row(configuration: configuration) }
}
#endif

#if os(macOS)
/// Up and down buttons for a sorted list; a grouped form has no drag to reorder.
/// Takes the same arguments as `onMove`.
struct MoveButtons: View {
    let index: Int
    let count: Int
    let move: (IndexSet, Int) -> Void
    var body: some View {
        HStack(spacing: 6) {
            Button { move(IndexSet(integer: index), index - 1) } label: { Image(systemName: "chevron.up") }
                .disabled(index <= 0)
                .accessibilityLabel(Text("Move up"))
            Button { move(IndexSet(integer: index), index + 2) } label: { Image(systemName: "chevron.down") }
                .disabled(index >= count - 1)
                .accessibilityLabel(Text("Move down"))
        }
        .buttonStyle(.borderless)
    }
}
#endif

extension View {
    @ViewBuilder func pvcsRowButton() -> some View {
        #if os(macOS)
        self.buttonStyle(RowButtonStyle())
        #else
        self
        #endif
    }

    /// macOS draws links in system blue whatever the tint is.
    @ViewBuilder func pvcsLink() -> some View {
        #if os(macOS)
        self.foregroundStyle(PrivycsColor.accent)
        #else
        self
        #endif
    }

    /// Delete by context menu on macOS, where a grouped form has no swipe.
    @ViewBuilder func pvcsDeleteMenu(_ delete: @escaping () -> Void) -> some View {
        #if os(macOS)
        self.contextMenu {
            Button(role: .destructive, action: delete) { Label("Delete", systemImage: "trash") }
        }
        #else
        self
        #endif
    }
}

#if os(macOS)
// MARK: - macOS shims for iOS-only SwiftUI modifiers
//
// These declare overloads with Privycs-owned parameter types. The SDK
// declarations are `@available(macOS, unavailable)` (along with their
// parameter enums), so on macOS overload resolution picks these — and on iOS
// they don't exist at all (guarded out), so the real SwiftUI modifiers run.

/// `.navigationBarTitleDisplayMode(_:)` — unavailable on macOS → no-op.
enum PvcsTitleDisplayMode { case automatic, inline, large }
extension View {
    func navigationBarTitleDisplayMode(_ mode: PvcsTitleDisplayMode) -> some View { self }
}

/// `.textInputAutocapitalization(_:)` — unavailable on macOS → no-op.
enum PvcsTextInputAutocapitalization { case never, words, sentences, characters }
extension View {
    func textInputAutocapitalization(_ style: PvcsTextInputAutocapitalization?) -> some View { self }
}

/// `.keyboardType(_:)` — unavailable on macOS → no-op.
enum PvcsKeyboardType {
    case `default`, URL, emailAddress, numberPad, decimalPad, asciiCapable, numbersAndPunctuation
}
extension View {
    func keyboardType(_ type: PvcsKeyboardType) -> some View { self }
}

/// `UIPasteboard.general.string` → `NSPasteboard.general` on macOS.
struct UIPasteboard {
    static let general = UIPasteboard()
    var string: String? {
        get { NSPasteboard.general.string(forType: .string) }
        nonmutating set {
            NSPasteboard.general.clearContents()
            if let v = newValue { NSPasteboard.general.setString(v, forType: .string) }
        }
    }
}
#endif
