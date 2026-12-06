import AppKit
import SwiftUI

// MARK: - Quiet Instrument design tokens

/// The Quiet Instrument palette, typography, and shared control styles.
///
/// Warm paper and graphite ink in light mode, night graphite and off-white ink in
/// dark mode. One Signal Orange, reserved for a live microphone (listening, an
/// active push-to-talk hold). Green / amber / red are semantic accents used
/// sparingly: healthy, working, stop.
enum QI {
    // MARK: Signal and semantic accents

    /// The single Signal Orange (`#FF5A1F`): live mic / active push-to-talk only.
    static let signal = Color(nsColor: NSColor(srgbHex: 0xFF5A1F))
    static let signalSoft = Color(nsColor: NSColor(srgbHex: 0xFF5A1F, alpha: 0.14))
    static let ok = Color(nsColor: NSColor(srgbHex: 0x2FB36B))
    static let warn = Color(nsColor: NSColor(srgbHex: 0xE0A100))
    static let danger = Color(nsColor: NSColor(srgbHex: 0xE5484D))

    // MARK: Adaptive surfaces

    static let window = adaptive(light: Tone(0xF8F7F4), dark: Tone(0x171716))
    static let windowBar = adaptive(light: Tone(0xF6F5F1, 0.86), dark: Tone(0x1C1C1B, 0.86))
    static let sidebar = adaptive(light: Tone(0xF1F0EC), dark: Tone(0x1B1B1A))
    static let code = adaptive(light: Tone(0xEFEEE9), dark: Tone(0x0F0F0E))

    // MARK: Ink

    static let ink = adaptive(light: Tone(0x111110), dark: Tone(0xF2F1EC))
    static let ink2 = adaptive(light: Tone(0x4A4944), dark: Tone(0xB8B7B0))
    static let ink3 = adaptive(light: Tone(0x6B6A64), dark: Tone(0x9A9992))
    static let ink4 = adaptive(light: Tone(0x94938C), dark: Tone(0x6F6E69))
    /// Text on an `ink` fill (user bubble, primary button).
    static let inkOn = adaptive(light: Tone(0xF8F7F4), dark: Tone(0x111110))

    // MARK: Hairlines and fills

    static let line = adaptive(light: Tone(0x111110, 0.09), dark: Tone(0xFFFFFA, 0.07))
    static let line2 = adaptive(light: Tone(0x111110, 0.16), dark: Tone(0xFFFFFA, 0.13))
    static let fill = adaptive(light: Tone(0x111110, 0.05), dark: Tone(0xFFFFFA, 0.05))
    static let fill2 = adaptive(light: Tone(0x111110, 0.08), dark: Tone(0xFFFFFA, 0.09))
    static let dotOff = adaptive(light: Tone(0x111110, 0.10), dark: Tone(0xFFFFFA, 0.08))

    // MARK: Emblem

    static let emblemBase = adaptive(light: Tone(0x141413), dark: Tone(0x232322))
    static let emblemDot = Color(nsColor: NSColor(srgbHex: 0xF5F4EF))

    // MARK: Geometry

    static let hairline: CGFloat = 0.5
    static let readingColumn: CGFloat = 680

    // MARK: Typography (SF Pro / SF Mono)

    static func display(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    static func text(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    static func mono(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    // MARK: Motion

    static let press = Animation.spring(response: 0.25, dampingFraction: 0.6)
    static let ease = Animation.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.3)
}

// MARK: - Adaptive color plumbing

/// A hex color with alpha. `Sendable`, so appearance providers can capture it.
private struct Tone: Sendable {
    let hex: UInt32
    let alpha: CGFloat
    init(_ hex: UInt32, _ alpha: CGFloat = 1) {
        self.hex = hex
        self.alpha = alpha
    }
}

private func adaptive(light: Tone, dark: Tone) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let tone = isDark ? dark : light
        return NSColor(srgbHex: tone.hex, alpha: tone.alpha)
    })
}

private extension NSColor {
    convenience init(srgbHex hex: UInt32, alpha: CGFloat = 1) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}

// MARK: - Shared building blocks

/// A 0.5 pt hairline rule.
struct QIHairline: View {
    var axis: Axis = .horizontal

    var body: some View {
        Rectangle()
            .fill(QI.line)
            .frame(
                width: axis == .vertical ? QI.hairline : nil,
                height: axis == .horizontal ? QI.hairline : nil
            )
    }
}

/// A small status LED: a solid dot with a soft halo.
struct QILed: View {
    let color: Color
    var size: CGFloat = 6
    var hollow = false

    var body: some View {
        Circle()
            .fill(hollow ? Color.clear : color)
            .overlay { Circle().strokeBorder(color, lineWidth: hollow ? 1.5 : 0) }
            .frame(width: size, height: size)
            .background(Circle().fill(color.opacity(0.22)).padding(-2))
    }
}

/// A quiet pill used for counts and short statuses.
struct QIChip<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 6) { content }
            .font(QI.text(11))
            .foregroundStyle(QI.ink2)
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(QI.fill, in: Capsule())
    }
}

/// Mono, uppercase, letter-spaced micro label.
struct QIEyebrow: View {
    let text: String
    var color: Color = QI.ink3

    var body: some View {
        Text(text.uppercased())
            .font(QI.mono(10, weight: .medium))
            .tracking(1.2)
            .foregroundStyle(color)
    }
}

// MARK: - Button styles

private struct QIPressEffect: ViewModifier {
    let pressed: Bool
    var scale: CGFloat = 0.97
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content
            .scaleEffect(pressed ? scale : 1)
            .animation(QI.press, value: pressed)
            .opacity(isEnabled ? 1 : 0.35)
    }
}

/// Header icon button: 30x28, quiet hover fill.
struct QIIconButtonStyle: ButtonStyle {
    var tint: Color = QI.ink2

    func makeBody(configuration: Configuration) -> some View {
        Content(configuration: configuration, tint: tint)
    }

    private struct Content: View {
        let configuration: Configuration
        let tint: Color
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(hovering ? QI.ink : tint)
                .frame(width: 30, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(hovering || configuration.isPressed ? QI.fill2 : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7))
                .modifier(QIPressEffect(pressed: configuration.isPressed, scale: 0.94))
                .onHover { hovering = $0 }
        }
    }
}

/// Primary action: solid graphite on paper.
struct QIPrimaryButtonStyle: ButtonStyle {
    var height: CGFloat = 36

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(QI.text(13, weight: .medium))
            .foregroundStyle(QI.inkOn)
            .padding(.horizontal, 14)
            .frame(height: height)
            .background(QI.ink, in: RoundedRectangle(cornerRadius: 9))
            .contentShape(RoundedRectangle(cornerRadius: 9))
            .modifier(QIPressEffect(pressed: configuration.isPressed, scale: 0.98))
    }
}

/// Secondary action: soft neutral fill.
struct QISecondaryButtonStyle: ButtonStyle {
    var height: CGFloat = 36

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(QI.text(13, weight: .medium))
            .foregroundStyle(QI.ink)
            .padding(.horizontal, 14)
            .frame(height: height)
            .background(
                configuration.isPressed ? QI.fill2.opacity(1.6) : QI.fill2,
                in: RoundedRectangle(cornerRadius: 9)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9))
            .modifier(QIPressEffect(pressed: configuration.isPressed, scale: 0.98))
    }
}

/// Text-only button for inline actions.
struct QILinkButtonStyle: ButtonStyle {
    var tint: Color = QI.ink2

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(QI.text(12))
            .foregroundStyle(tint)
            .opacity(configuration.isPressed ? 0.6 : 1)
            .modifier(QIPressEffect(pressed: false))
    }
}

/// Round control for the voice dock (mute / interrupt / end).
struct QIRoundButtonStyle: ButtonStyle {
    enum Kind { case neutral, bare, active, danger }
    var kind: Kind = .neutral
    var diameter: CGFloat = 36
    var tint: Color = QI.ink2

    func makeBody(configuration: Configuration) -> some View {
        Content(configuration: configuration, kind: kind, diameter: diameter, tint: tint)
    }

    private struct Content: View {
        let configuration: Configuration
        let kind: Kind
        let diameter: CGFloat
        let tint: Color
        @State private var hovering = false

        private var foreground: Color {
            switch kind {
            case .neutral, .bare: return hovering ? QI.ink : tint
            case .active: return QI.inkOn
            case .danger: return QI.danger
            }
        }

        private var background: Color {
            switch kind {
            case .neutral: return hovering ? QI.fill2.opacity(1.5) : QI.fill2
            case .bare: return hovering || configuration.isPressed ? QI.fill2 : Color.clear
            case .active: return QI.ink
            case .danger: return hovering ? QI.danger.opacity(0.18) : QI.danger.opacity(0.10)
            }
        }

        var body: some View {
            configuration.label
                .font(.system(size: diameter * 0.38, weight: .regular))
                .foregroundStyle(foreground)
                .frame(width: diameter, height: diameter)
                .background(background, in: Circle())
                .contentShape(Circle())
                .modifier(QIPressEffect(pressed: configuration.isPressed, scale: 0.93))
                .onHover { hovering = $0 }
        }
    }
}

/// A quiet bordered text field background used by the composer, switcher, and Settings.
struct QIFieldBackground: ViewModifier {
    var radius: CGFloat = 8

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(QI.fill, in: RoundedRectangle(cornerRadius: radius))
            .overlay(
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(QI.line, lineWidth: QI.hairline)
            )
    }
}

extension View {
    func qiField(radius: CGFloat = 8) -> some View {
        modifier(QIFieldBackground(radius: radius))
    }

    /// Keyboard glyph in a quiet small label.
    func qiKeycap() -> some View {
        font(QI.text(11))
            .foregroundStyle(QI.ink3)
            .tracking(0.2)
    }
}
