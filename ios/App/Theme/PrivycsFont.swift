import SwiftUI

/// Privycs design-system typography for SwiftUI — Inter (sans, the UI
/// typeface) + Fira Code (mono, for technical labels / stats / chips /
/// numerals). Bundled under App/Resources/Fonts and registered via
/// UIAppFonts in project.yml. Resolved by PostScript name.
///
/// All helpers use `Font.custom(_:size:relativeTo:)` so the fonts still
/// scale with Dynamic Type, matching the system-font behaviour they
/// replace. Apply `PrivycsFont.inter(...)` / `PrivycsFont.mono(...)`
/// wherever a `.system(...)` font was used; set a global default once at
/// the app root via `.font(PrivycsFont.inter(17))`.
enum PrivycsFont {

    static func inter(
        _ size: CGFloat,
        _ weight: Font.Weight = .regular,
        relativeTo style: Font.TextStyle = .body
    ) -> Font {
        Font.custom(interPostScriptName(for: weight), size: size, relativeTo: style)
    }

    static func mono(
        _ size: CGFloat,
        _ weight: Font.Weight = .regular,
        relativeTo style: Font.TextStyle = .body
    ) -> Font {
        Font.custom(firaPostScriptName(for: weight), size: size, relativeTo: style)
    }

    /// UI text at a fixed size: the system font on iOS, Inter on macOS, where
    /// it is the typeface of everything around it.
    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        #if os(macOS)
        return inter(max(size, 10.5), weight)
        #else
        return .system(size: size, weight: weight)
        #endif
    }

    // MARK: Text styles
    //
    // On iOS these are the system styles. On macOS the system styles are only
    // 10-13 pt and set in the system font, which next to the 17 pt Inter
    // default looked unstyled, so the Mac app gets Inter in matching sizes.
    #if os(macOS)
    static let base        = inter(14)
    static let body        = inter(14)
    static let callout     = inter(13, relativeTo: .callout)
    static let subheadline = inter(13, .semibold, relativeTo: .subheadline)
    static let caption     = inter(12, relativeTo: .caption)
    static let caption2    = inter(11.5, relativeTo: .caption2)
    static let captionMono = mono(12, relativeTo: .caption)
    static let caption2Mono = mono(11.5, relativeTo: .caption2)
    #else
    static let base        = inter(17)
    static let body        = Font.body
    static let callout     = Font.callout
    static let subheadline = Font.subheadline
    static let caption     = Font.caption
    static let caption2    = Font.caption2
    static let captionMono = Font.caption.monospaced()
    static let caption2Mono = Font.caption2.monospaced()
    #endif

    // MARK: PostScript name mapping (static weights bundled)

    private static func interPostScriptName(for weight: Font.Weight) -> String {
        switch weight {
        case .bold, .heavy, .black:        return "Inter-Bold"
        case .semibold:                    return "Inter-SemiBold"
        case .medium:                      return "Inter-Medium"
        default:                           return "Inter-Regular"
        }
    }

    private static func firaPostScriptName(for weight: Font.Weight) -> String {
        switch weight {
        case .semibold, .bold, .heavy, .black: return "FiraCode-SemiBold"
        case .medium:                          return "FiraCode-Medium"
        default:                               return "FiraCode-Regular"
        }
    }
}
