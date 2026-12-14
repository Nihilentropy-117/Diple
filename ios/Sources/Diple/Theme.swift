import DipleCore
import SwiftUI

/// Colors, shapes and type for one look. Standard leaves every system default alone.
struct Theme {
    let id: AppTheme
    var scheme: ColorScheme?
    var accent: Color?
    /// Second accent, for status text and effects.
    var hot: Color = .accentColor
    var background: Color?
    /// List rows and cards.
    var surface: Color?
    /// Navigation bar, tab bar and the mini player.
    var bar: Color?
    var separator: Color?
    var fontDesign: Font.Design?
    var buttonFill: Color = .accentColor
    var buttonShadow: Color = .clear

    var isStyled: Bool { id != .system }

    static func named(_ id: AppTheme) -> Theme {
        switch id {
        case .system:
            return Theme(id: .system)
        case .cyber:
            // Neon on near-black: cyan controls, magenta and yellow highlights, cut corners.
            return Theme(
                id: .cyber, scheme: .dark,
                accent: Color(hex: 0x00F0FF), hot: Color(hex: 0xFCEE0A),
                background: Color(hex: 0x08070F), surface: Color(hex: 0x15122A), bar: Color(hex: 0x0D0B1A),
                separator: Color(hex: 0x00F0FF).opacity(0.25), fontDesign: .monospaced,
                buttonFill: Color(hex: 0xFF2A6D), buttonShadow: Color(hex: 0x00F0FF))
        case .retro:
            // DOS text mode: the 16-color palette, square corners, hard drop shadows.
            return Theme(
                id: .retro, scheme: .dark,
                accent: Color(hex: 0xFFFF55), hot: Color(hex: 0x55FFFF),
                background: Color(hex: 0x0000AA), surface: Color(hex: 0x000078), bar: Color(hex: 0x000050),
                separator: Color(hex: 0x5555FF), fontDesign: .monospaced,
                buttonFill: Color(hex: 0x00AA00), buttonShadow: .black)
        }
    }

    /// Outline for covers, buttons and cards.
    func shape(radius: CGFloat) -> AnyShape {
        switch id {
        case .system: return AnyShape(RoundedRectangle(cornerRadius: radius))
        case .cyber: return AnyShape(Chamfer(cut: radius))
        case .retro: return AnyShape(Rectangle())
        }
    }

    /// Fill for the mini player and other bars drawn by hand.
    var barStyle: AnyShapeStyle {
        bar.map { AnyShapeStyle($0) } ?? AnyShapeStyle(Material.bar)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

private struct ThemeKey: EnvironmentKey {
    static let defaultValue = Theme.named(.system)
}

extension EnvironmentValues {
    var theme: Theme {
        get { self[ThemeKey.self] }
        set { self[ThemeKey.self] = newValue }
    }
}

extension View {
    /// Apply a theme to a whole window or sheet.
    func themed(_ theme: Theme) -> some View {
        environment(\.theme, theme)
            .tint(theme.accent)
            .preferredColorScheme(theme.scheme)
            .fontDesign(theme.fontDesign)
    }

    /// Theme background and bars for one screen. Put it directly on the List, Form or ScrollView.
    func themedScreen() -> some View { modifier(ThemedScreen()) }

    /// The big call-to-action button, in the theme's style.
    func themedProminentButton() -> some View { modifier(ThemedProminentButton()) }

    /// Split the color channels apart, with a jolt now and then while `active`.
    func glitch(active: Bool = true) -> some View { modifier(Glitch(active: active)) }
}

private struct ThemedScreen: ViewModifier {
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        if let background = theme.background, let bar = theme.bar {
            content
                .scrollContentBackground(.hidden)
                .background(background)
                .toolbarBackground(bar, for: .navigationBar, .tabBar)
                .toolbarBackground(.visible, for: .navigationBar, .tabBar)
        } else {
            content
        }
    }
}

private struct ThemedProminentButton: ViewModifier {
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        if theme.isStyled {
            content.buttonStyle(SlabButtonStyle(theme: theme))
        } else {
            content.buttonStyle(.borderedProminent)
        }
    }
}

/// A flat slab over a hard offset shadow; pressing pushes it into the shadow.
private struct SlabButtonStyle: ButtonStyle {
    let theme: Theme

    func makeBody(configuration: Configuration) -> some View {
        let depth: CGFloat = 5
        let shift: CGFloat = configuration.isPressed ? depth : 0
        let shape = theme.shape(radius: 10)
        return configuration.label
            .padding(.vertical, 8)
            .padding(.horizontal, 14)
            .foregroundStyle(Color.black)
            .background(shape.fill(theme.buttonFill))
            .offset(x: shift, y: shift)
            .background(shape.fill(theme.buttonShadow).offset(x: depth, y: depth))
            .padding(.trailing, depth)
            .padding(.bottom, depth)
    }
}

/// A rectangle with its top-left and bottom-right corners cut off.
struct Chamfer: Shape {
    var cut: CGFloat

    func path(in rect: CGRect) -> Path {
        let c = min(cut, min(rect.width, rect.height) / 2)
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + c, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - c))
        p.addLine(to: CGPoint(x: rect.maxX - c, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + c))
        p.closeSubpath()
        return p
    }
}

/// Dark horizontal lines, as on a CRT.
struct Scanlines: View {
    var body: some View {
        Canvas { context, size in
            var y: CGFloat = 0
            while y < size.height {
                context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 1)), with: .color(.black.opacity(0.3)))
                y += 3
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct Glitch: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let moving = active && !reduceMotion
        TimelineView(.animation(minimumInterval: Self.step, paused: !moving)) { timeline in
            let shift = moving ? Self.shift(at: timeline.date) : CGSize(width: 1, height: 0)
            // Red goes one way, green and blue the other; where they still overlap the original shows.
            ZStack {
                content
                    .colorMultiply(Color(red: 1, green: 0, blue: 0))
                    .offset(x: shift.width, y: shift.height)
                content
                    .colorMultiply(Color(red: 0, green: 1, blue: 1))
                    .offset(x: -shift.width)
                    .blendMode(.screen)
            }
            .compositingGroup()
        }
    }

    private static let step = 0.09

    /// Mostly a one-point split; about one frame in seven jumps further. Fixed per frame, so
    /// redraws within a frame agree.
    private static func shift(at date: Date) -> CGSize {
        var x = UInt64(max(0, date.timeIntervalSinceReferenceDate) / step) &* 0x9E37_79B9_7F4A_7C15
        x ^= x >> 29
        x = x &* 0xBF58_476D_1CE4_E5B9
        x ^= x >> 32
        let roll = x % 100
        guard roll >= 86 else { return CGSize(width: 1, height: 0) }
        let width = CGFloat(2 + (x >> 8) % 6)
        let height = CGFloat((x >> 16) % 3) - 1
        return CGSize(width: roll % 2 == 0 ? width : -width, height: height)
    }
}

/// The block cursor of a text-mode prompt.
struct BlinkingCursor: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.periodic(from: Date(timeIntervalSinceReferenceDate: 0), by: 0.5)) { timeline in
            let on = reduceMotion || Int(timeline.date.timeIntervalSinceReferenceDate * 2) % 2 == 0
            Text("\u{2588}").opacity(on ? 1 : 0)
        }
        .accessibilityHidden(true)
    }
}

/// One line of flavor above the cover on the play screen. Nothing in the standard theme.
struct ThemeStatusLine: View {
    let playing: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        switch theme.id {
        case .system:
            EmptyView()
        case .cyber:
            Text(playing ? "// SIGNAL LIVE" : "// STANDBY")
                .font(.caption.weight(.bold))
                .foregroundStyle(theme.hot)
                .glitch(active: playing)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .retro:
            HStack(spacing: 0) {
                Text("C:\\DIPLE>" + (playing ? "PLAY" : "PAUSE"))
                BlinkingCursor()
            }
            .font(.caption.weight(.bold))
            .foregroundStyle(theme.hot)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Frame and effects around the large cover on the play screen.
struct CoverChrome: ViewModifier {
    let playing: Bool
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        let shape = theme.shape(radius: 12)
        switch theme.id {
        case .system:
            content.clipShape(shape)
        case .cyber:
            content
                .overlay(Scanlines())
                .clipShape(shape)
                .glitch(active: playing)
                .overlay(shape.stroke(theme.accent ?? .clear, lineWidth: 1.5))
                .shadow(color: theme.buttonFill.opacity(0.55), radius: 16)
        case .retro:
            content
                .overlay(Scanlines())
                .clipShape(shape)
                .overlay(shape.stroke(Color(hex: 0xAAAAAA), lineWidth: 2))
                .background(Color.black.offset(x: 8, y: 8))
        }
    }
}
