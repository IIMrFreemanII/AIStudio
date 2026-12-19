import AIStudioLibrary
import AppKit
import CoreText
import SwiftUI

// The MetalGraphics Frosted Glass design system in SwiftUI: fonts, text styles, shadows, appearance and the root
// modifier every window's content goes through. Colours and metrics are generated into MGTokens.swift.

/// A text style from the tokens.
package struct MGTextStyle {
    package let size: CGFloat
    package let weight: Int
    package var font: Font { MGFonts.font(size: size, weight: weight) }
    package var nsFont: NSFont { MGFonts.nsFont(size: size, weight: weight) }
}

/// A shadow from the tokens (CSS blur; SwiftUI's radius is about half of it).
package struct MGShadowSpec {
    package let x: CGFloat
    package let y: CGFloat
    package let blur: CGFloat
    package let color: Color
    package init(x: CGFloat, y: CGFloat, blur: CGFloat, color: Color) { self.x = x; self.y = y; self.blur = blur; self.color = color }
}

extension View {
    package func mgShadow(_ s: MGShadowSpec) -> some View {
        shadow(color: s.color, radius: s.blur / 2, x: s.x, y: s.y)
    }
}

/// JetBrains Mono, bundled (SIL OFL): registered for this process at launch. If that fails the app falls back to the
/// system monospaced font, never to a missing one.
package enum MGFonts {
    package private(set) static var registered = false

    package static func register() {
        guard !registered else { return }
        let dir = Bundle.module.url(forResource: "Fonts", withExtension: nil)
        let files = (dir.flatMap { try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) } ?? [])
            .filter { ["woff2", "woff", "ttf", "otf"].contains($0.pathExtension.lowercased()) }
        for url in files { CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil) }
        registered = NSFont(name: postScriptName(weight: 400), size: 13) != nil
    }

    package static func postScriptName(weight: Int) -> String {
        switch weight {
        case ..<450: return "JetBrainsMono-Regular"
        case ..<550: return "JetBrainsMono-Medium"
        case ..<650: return "JetBrainsMono-SemiBold"
        default: return "JetBrainsMono-Bold"
        }
    }

    package static func font(size: CGFloat, weight: Int) -> Font {
        registered ? .custom(postScriptName(weight: weight), fixedSize: size)
            : .system(size: size, weight: Font.Weight(mgWeight: weight), design: .monospaced)
    }

    package static func nsFont(size: CGFloat, weight: Int) -> NSFont {
        NSFont(name: postScriptName(weight: weight), size: size)
            ?? .monospacedSystemFont(ofSize: size, weight: NSFont.Weight(mgWeight: weight))
    }

    /// The face the UI draws with (for logs and snapshots).
    package static var description: String { registered ? "JetBrains Mono" : "system monospaced (JetBrains Mono not registered)" }
}

extension Font.Weight {
    package init(mgWeight w: Int) {
        switch w {
        case ..<450: self = .regular
        case ..<550: self = .medium
        case ..<650: self = .semibold
        default: self = .bold
        }
    }

    package var mgValue: Int {
        switch self {
        case .medium: return 500
        case .semibold: return 600
        case .bold, .heavy, .black: return 700
        default: return 400
        }
    }
}

extension NSFont.Weight {
    package init(mgWeight w: Int) {
        switch w {
        case ..<450: self = .regular
        case ..<550: self = .medium
        case ..<650: self = .semibold
        default: self = .bold
        }
    }
}

extension Font {
    /// JetBrains Mono at a size (the `.system(size:weight:design:)` of this design system; `design` is ignored).
    package static func mg(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design? = nil) -> Font {
        MGFonts.font(size: size, weight: weight.mgValue)
    }

    package static var mgLargeTitle: Font { MGType.largeTitle.font }
    package static var mgTitle: Font { MGType.title.font }
    package static var mgTitle2: Font { MGType.title2.font }
    package static var mgTitle3: Font { MGType.title3.font }
    package static var mgHeadline: Font { MGType.headline.font }
    package static var mgBody: Font { MGType.body.font }
    package static var mgCallout: Font { MGType.callout.font }
    package static var mgSubheadline: Font { MGType.subheadline.font }
    package static var mgFootnote: Font { MGType.footnote.font }
    package static var mgMono: Font { MGType.mono.font }
}

/// Light, dark, or whatever macOS is set to (Settings › Appearance).
package enum MGAppearance: String, CaseIterable, Identifiable {
    case system, light, dark
    package var id: String { rawValue }
    package var title: String { rawValue.capitalized }
    package var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// Every window's root: the font, label colour, accent, control styles and appearance.
package struct MGRoot: ViewModifier {
    @AppStorage("appearance", store: AppDefaults.shared) private var appearance = MGAppearance.system.rawValue

    package func body(content: Content) -> some View {
        content
            .font(.mgBody)
            .foregroundStyle(MG.label)
            .tint(MG.accent)
            .buttonStyle(.mg(.bordered))
            .textFieldStyle(MGTextFieldStyle())
            .toggleStyle(MGSwitchStyle())
            .labeledContentStyle(MGLabeledContentStyle())
            .preferredColorScheme((MGAppearance(rawValue: appearance) ?? .system).colorScheme)
    }
}

extension View {
    package func mgRoot() -> some View { modifier(MGRoot()) }

    /// A 0.5 pt hairline in the separator colour, drawn inside the shape's edge.
    package func mgHairline<S: InsettableShape>(_ shape: S, color: Color = MG.separator) -> some View {
        overlay(shape.strokeBorder(color, lineWidth: 0.5))
    }
}

/// A 0.5 pt separator line (horizontal by default), or the 1 pt gap between docked panels.
package struct MGDivider: View {
    package var vertical = false
    package var gap = false

    package init(vertical: Bool = false, gap: Bool = false) { self.vertical = vertical; self.gap = gap }

    package var body: some View {
        Rectangle()
            .fill(gap ? MG.gapTint : MG.separator)
            .frame(width: vertical ? (gap ? 1 : 0.5) : nil, height: vertical ? nil : (gap ? 1 : 0.5))
    }
}
