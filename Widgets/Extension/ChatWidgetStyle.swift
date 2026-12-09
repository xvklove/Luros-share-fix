import SwiftUI

/// The widgets' colours: the leaf's green, iGhostVT's amber and red, and a
/// plain white or black ground, each with a variant for light and for dark.
struct WidgetTheme {
    let isDark: Bool
    let isTinted: Bool

    init(_ colorScheme: ColorScheme, tinted: Bool = false) {
        isDark = colorScheme == .dark
        isTinted = tinted
    }

    /// The island is black in both appearances.
    static let island = WidgetTheme(.dark)

    var ground: Color {
        isDark ? .black : .white
    }

    var ink: Color {
        if isTinted { return .primary }
        return isDark ? .white : Color(hex: 0x111111)
    }

    /// Text that is not the point. At 62% of the ink it still clears 4.5:1 on
    /// the ground in both appearances, where half of it did not in the light.
    var secondaryInk: Color {
        if isTinted { return .secondary }
        return ink.opacity(0.62)
    }

    var braces: Color {
        isDark ? Color(hex: 0xF4F6FA) : Color(hex: 0x1F242E)
    }

    var green: Color {
        isDark ? Color(hex: 0x2BD17E) : Color(hex: 0x12945A)
    }

    var amber: Color {
        isDark ? Color(hex: 0xFFB833) : Color(hex: 0xD08200)
    }

    var red: Color {
        isDark ? Color(hex: 0xFF6161) : Color(hex: 0xD03A33)
    }

    /// The idle dot: quiet, but visible on both grounds — at 24% of black it
    /// all but vanished on white.
    var idle: Color {
        isDark ? Color.white.opacity(0.45) : Color.black.opacity(0.45)
    }

    func color(for status: ChatWidgetSnapshot.Chat.Status) -> Color {
        switch status {
        case .working: green
        case .waiting: amber
        case .done: idle
        case .failed: red
        }
    }
}

/// The three gaps the widgets use, iGhostVT's: between rows, between lines
/// and a row's parts, and the card's padding.
enum WidgetSpacing {
    static let row: CGFloat = 4
    static let line: CGFloat = 8
    static let card: CGFloat = 16
    /// The dot and its gap, so a "more" line starts where titles do.
    static let dotColumn: CGFloat = 8 + line
}

extension Color {
    init(hex: Int) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1,
        )
    }
}

extension Font {
    /// SF Pro Rounded at a text style, so the widgets follow Dynamic Type;
    /// Han characters fall back to the system's own.
    static func rounded(_ style: Font.TextStyle, _ weight: Font.Weight = .regular) -> Font {
        .system(style, design: .rounded).weight(weight)
    }
}

extension View {
    /// The widget's ground. From iOS 17 the system draws it and keeps the
    /// content margins; before, the content pads itself as the system would.
    @ViewBuilder
    func widgetGround(_ color: Color) -> some View {
        if #available(iOS 17.0, *) {
            containerBackground(for: .widget) { color }
        } else {
            padding(WidgetSpacing.card).background(color)
        }
    }
}

// MARK: - The mark: the icon's L and its dot, with no plate

/// The L, in the icon's 1024-unit space: the stem down, the foot across.
private struct LShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 395, y: 300))
        path.addLine(to: CGPoint(x: 395, y: 668))
        path.addLine(to: CGPoint(x: 650, y: 668))
        return path.applying(MarkView.transform(rect))
    }
}

/// Luros's mark, drawn rather than looked up: the app icon's L and its teal
/// dot, on whatever ground the widget gives it. The extension carries no
/// image, and the strokes stay crisp at every size. Decorative to VoiceOver.
struct MarkView: View {
    let size: CGFloat
    /// The L's colour: white on the island, the theme's ink on a card.
    let braces: Color

    /// The dot's colour, the icon's own, in both appearances.
    private static let dot = Color(hex: 0x3FD9D6)
    /// The square around the icon's centre that holds the mark.
    private static let crop: CGFloat = 660

    var body: some View {
        ZStack {
            LShape().stroke(
                braces,
                style: StrokeStyle(
                    lineWidth: max(1.5, 118 * size / Self.crop),
                    lineCap: .round,
                    lineJoin: .round,
                ),
            )
            Circle()
                .fill(Self.dot)
                .frame(width: size * 124 / Self.crop, height: size * 124 / Self.crop)
                .offset(x: size * 236 / Self.crop, y: -size * 212 / Self.crop)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    fileprivate static func transform(_ rect: CGRect) -> CGAffineTransform {
        let scale = rect.width / crop
        return CGAffineTransform(translationX: rect.minX, y: rect.minY)
            .scaledBy(x: scale, y: scale)
            .translatedBy(x: -(512 - crop / 2), y: -(512 - crop / 2))
    }
}

/// A status dot, decorative: the row says the status in words to VoiceOver.
struct StatusDot: View {
    let color: Color

    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
    }
}
