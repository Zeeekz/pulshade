import SwiftUI

/// One of the complete looks: every surface, text colour and accent comes from here.
struct Theme: Identifiable, Equatable {
    let id: String
    let name: String
    let scheme: ColorScheme
    let colors: [Color]
    let ink: Palette

    /// The accent for text, icons and thin lines: dark enough to read on the theme's background.
    var accent: Color { colors[0] }
    /// The accent as a filled shape (buttons, badges), with `Ink.onAccent` on top. Brighter than `accent` in Light.
    var fill: Color { ink.fill }
    /// The bubble of the PULSHADE mark: dark on a light theme, white on a dark one, like the app's two icons.
    var markBubble: Color { scheme == .light ? .hex(0x0D1117) : .white }
    /// The heartbeat in it.
    var markPulse: LinearGradient {
        LinearGradient(colors: scheme == .light ? [.hex(0x40E0D0), .hex(0x40E0D0)] : [.hex(0x40E0D0), .hex(0x6A78FF)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    /// The full palette, kept for the logo and onboarding artwork.
    var vivid: LinearGradient {
        LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    /// Accent tinted for backgrounds of selected things.
    var wash: Color { colors[0].opacity(scheme == .light ? 0.12 : 0.14) }

    static let light = Theme(id: "light", name: "Light", scheme: .light,
                             colors: [.hex(0x08756C), .hex(0x6A78FF), .hex(0x40E0D0)],
                             ink: Palette(void: .hex(0xFFFFFF), base: .hex(0xFFFFFF), surface: .hex(0xF4F4F7),
                                          raised: .hex(0xECECF0), hover: .hex(0xE2E2E8), line: .black.opacity(0.08),
                                          text: .black.opacity(0.88), dim: .black.opacity(0.6), faint: .black.opacity(0.52),
                                          onAccent: .hex(0x0D1117), fill: .hex(0x40E0D0),
                                          bubble: .hex(0x40E0D0), onBubble: .hex(0x0D1117)))
    static let dark = Theme(id: "dark", name: "Dark", scheme: .dark,
                            colors: [.hex(0x4FD8BC), .hex(0x6E63F2), .hex(0xA35BE6)],
                            ink: Palette(void: .hex(0x0D0D10), base: .hex(0x0D0D10), surface: .hex(0x1A1A1E),
                                         raised: .hex(0x232328), hover: .hex(0x2E2E34), line: .white.opacity(0.08),
                                         text: .white.opacity(0.94), dim: .white.opacity(0.64), faint: .white.opacity(0.5),
                                         onAccent: .black, fill: .hex(0x4FD8BC), bubble: .hex(0x176B5D), onBubble: .white))
    /// Soft charcoal grays, a step lighter than Dark, with a chartreuse accent that pops against them.
    static let graphite = Theme(id: "graphite", name: "Graphite", scheme: .dark,
                                colors: [.hex(0xC8F560), .hex(0x7FE3C4), .hex(0xF2C66E)],
                                ink: Palette(void: .hex(0x1E2024), base: .hex(0x1E2024), surface: .hex(0x282A2F),
                                             raised: .hex(0x32353B), hover: .hex(0x3C4047), line: .white.opacity(0.09),
                                             text: .white.opacity(0.92), dim: .white.opacity(0.66), faint: .white.opacity(0.54),
                                             onAccent: .hex(0x14170A), fill: .hex(0xC8F560), bubble: .hex(0x4C651A), onBubble: .white))

    static let all: [Theme] = [light, dark, graphite]

    /// Themes that were removed open as the closest one left; unknown ids open as Dark.
    static func named(_ id: String) -> Theme {
        switch id {
        case "sand": light
        case "midnight", "pulse": dark
        default: all.first { $0.id == id } ?? dark
        }
    }
}

/// The colours of one theme's surfaces and text.
struct Palette: Equatable {
    var void, base, surface, raised, hover, line, text, dim, faint: Color
    /// Text and icons drawn on `fill`, the accent as a filled shape.
    var onAccent, fill: Color
    /// Your own messages, a shade of the accent, and the text on them.
    var bubble, onBubble: Color
}

/// Signature colours people pick for themselves. Bright enough to glow on the dark background.
enum Signature {
    static let colors: [Color] = [
        .hex(0x2EF2C8), .hex(0x5C9DFF), .hex(0x8B5CFF), .hex(0xD45CFF), .hex(0xFF5FA2),
        .hex(0xFF6B4A), .hex(0xFFB547), .hex(0xC6F24A), .hex(0x4AE36B), .hex(0xE6E8F0),
    ]

    static func color(_ index: Int?, seed: String) -> Color {
        colors[(index ?? seed.stableHash).wrapped(colors.count)]
    }
}

/// The current theme's surfaces and text. Reading these inside a view's body ties the view to the theme,
/// so it redraws when the theme changes.
enum Ink {
    /// Where the current theme comes from: the app model, once it exists.
    nonisolated(unsafe) static var source: () -> Theme = { .dark }
    private static var palette: Palette { source().ink }

    static var void: Color { palette.void }
    static var base: Color { palette.base }
    static var surface: Color { palette.surface }
    static var raised: Color { palette.raised }
    static var hover: Color { palette.hover }
    static var line: Color { palette.line }
    static var text: Color { palette.text }
    static var dim: Color { palette.dim }
    static var faint: Color { palette.faint }
    static var onAccent: Color { palette.onAccent }
    static var bubble: Color { palette.bubble }
    static var onBubble: Color { palette.onBubble }
    static var scheme: ColorScheme { source().scheme }
}

/// Section title used at the top of each area.
struct Heading: View {
    var title: String
    var body: some View {
        Text(title)
            .font(.system(size: 20, weight: .bold))
            .foregroundStyle(Ink.text)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension Int {
    /// This number as an index into something `count` long. Negative ones wrap too, so a number sent by someone
    /// else can never point outside.
    func wrapped(_ count: Int) -> Int { ((self % count) + count) % count }
}

extension Color {
    static func hex(_ value: UInt32) -> Color {
        Color(red: Double((value >> 16) & 0xFF) / 255,
              green: Double((value >> 8) & 0xFF) / 255,
              blue: Double(value & 0xFF) / 255)
    }
}

private struct ThemeKey: EnvironmentKey {
    static let defaultValue = Theme.dark
}

extension EnvironmentValues {
    var theme: Theme {
        get { self[ThemeKey.self] }
        set { self[ThemeKey.self] = newValue }
    }
}

// MARK: - Reusable styling

/// A quiet card: one flat surface, no edge.
struct Glass: ViewModifier {
    var radius: CGFloat = 12
    func body(content: Content) -> some View {
        content
            .background(Ink.surface, in: .rect(cornerRadius: radius))
    }
}

extension View {
    func glass(_ radius: CGFloat = 12) -> some View { modifier(Glass(radius: min(radius, 14))) }
}

/// The primary action as a small button: a flat accent fill.
struct GlowButtonStyle: ButtonStyle {
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var enabled
    var size: CGFloat = 44

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: size * 0.36, weight: .semibold))
            .foregroundStyle(Ink.onAccent.opacity(0.85))
            .frame(minWidth: size, minHeight: size)
            .padding(.horizontal, 2)
            .background(theme.fill, in: .rect(cornerRadius: size * 0.32))
            .opacity(enabled ? 1 : 0.4)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
    }
}

/// A full-width call to action: the main thing to do on a screen.
struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(Ink.onAccent.opacity(0.9))
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(theme.fill, in: .rect(cornerRadius: 14))
            .opacity(enabled ? (configuration.isPressed ? 0.85 : 1) : 0.4)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
            .contentShape(.rect)
    }
}

/// A full-width alternative to the primary button.
struct SecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(Ink.text)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(configuration.isPressed ? Ink.hover : Ink.raised, in: .rect(cornerRadius: 14))
            .opacity(enabled ? 1 : 0.4)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
            .contentShape(.rect)
    }
}

/// A quiet square-ish icon button.
struct IconButtonStyle: ButtonStyle {
    var size: CGFloat = 34
    var active = false
    @Environment(\.theme) private var theme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: size * 0.42, weight: .medium))
            .foregroundStyle(active ? AnyShapeStyle(theme.accent) : AnyShapeStyle(Ink.dim))
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.3)
                .fill(active ? AnyShapeStyle(theme.wash) : AnyShapeStyle(configuration.isPressed ? Ink.hover : Ink.raised)))
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
            .contentShape(RoundedRectangle(cornerRadius: size * 0.3))
    }
}

/// An icon button for the top bar and the writing bar: just the icon, with room around it for a finger. `prominent`
/// puts it on a filled circle, for the one main action (Send).
struct BarButtonStyle: ButtonStyle {
    var prominent = false
    /// Colours the glyph, such as the accent; plain buttons use the text colour.
    var tint: AnyShapeStyle?
    var size: CGFloat = 44
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: prominent ? size * 0.43 : 20, weight: prominent ? .semibold : .regular))
            .foregroundStyle(prominent ? AnyShapeStyle(Ink.onAccent.opacity(0.9)) : (tint ?? AnyShapeStyle(Ink.text)))
            .frame(width: size, height: size)
            .background { if prominent { Circle().fill(theme.fill) } }
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .opacity(enabled ? (configuration.isPressed && !prominent ? 0.5 : 1) : 0.4)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
            .contentShape(Circle())
    }
}

struct PulseFieldStyle: TextFieldStyle {
    @Environment(\.theme) private var theme
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .font(.system(size: 14))
            .foregroundStyle(Ink.text)
            .padding(.horizontal, 14)
            .frame(height: 38)
            .background(Ink.raised, in: .rect(cornerRadius: 10))
    }
}
