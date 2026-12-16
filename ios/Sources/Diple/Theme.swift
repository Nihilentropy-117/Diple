import DipleCore
import SwiftUI

/// Colors, shapes and type for one look. Cupertino leaves every system default alone.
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
    /// A hairline along the top of bars drawn by hand.
    var barEdge: Color?
    var fontDesign: Font.Design?
    var buttonFill: Color = .accentColor
    var buttonShadow: Color = .clear

    var isStyled: Bool { id != .system }

    static func named(_ id: AppTheme) -> Theme {
        switch id {
        case .system:
            return Theme(id: .system)
        case .cyber:
            // Night City. Neon on near-black: cyan controls, magenta and yellow highlights, cut corners.
            return Theme(
                id: .cyber, scheme: .dark,
                accent: Color(hex: 0x00F0FF), hot: Color(hex: 0xFCEE0A),
                background: Color(hex: 0x08070F), surface: Color(hex: 0x15122A), bar: Color(hex: 0x0D0B1A),
                separator: Color(hex: 0x00F0FF).opacity(0.25), barEdge: Color(hex: 0x00F0FF), fontDesign: .monospaced,
                buttonFill: Color(hex: 0xFF2A6D), buttonShadow: Color(hex: 0x00F0FF))
        case .retro:
            // Chicago. A mid-nineties desktop: silver faces, white fields, navy selection, and
            // every button a raised bevel that sinks when pressed.
            return Theme(
                id: .retro, scheme: .light,
                accent: Win95.navy,
                background: Win95.silver, surface: .white, bar: Win95.silver,
                separator: Win95.shadow, barEdge: .white)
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

    /// The row of transport buttons on the play screen.
    func themedTransport() -> some View { modifier(ThemedTransport()) }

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
        switch theme.id {
        case .system: content.buttonStyle(.borderedProminent)
        case .cyber: content.buttonStyle(SlabButtonStyle(theme: theme))
        case .retro: content.buttonStyle(BevelButtonStyle())
        }
    }
}

private struct ThemedTransport: ViewModifier {
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        if theme.id == .retro {
            content.buttonStyle(BevelButtonStyle(minWidth: 52, minHeight: 46))
        } else {
            content
        }
    }
}

/// The sixteen-color desktop's grays and its title-bar blue.
enum Win95 {
    static let silver = Color(hex: 0xC0C0C0)
    static let light = Color(hex: 0xDFDFDF)
    static let shadow = Color(hex: 0x808080)
    static let navy = Color(hex: 0x000080)
}

/// A silver face with the two-line edge of a nineties control: lit from the top left when
/// raised, from the bottom right when sunken.
struct Bevel: View {
    var raised = true
    var face: Color = Win95.silver

    var body: some View {
        Canvas { context, size in
            let whole = CGRect(origin: .zero, size: size)
            context.fill(Path(whole), with: .color(face))
            if raised {
                Self.ring(&context, whole, topLeft: .white, bottomRight: .black)
                Self.ring(&context, whole.insetBy(dx: 1, dy: 1), topLeft: Win95.light, bottomRight: Win95.shadow)
            } else {
                Self.ring(&context, whole, topLeft: Win95.shadow, bottomRight: .white)
                Self.ring(&context, whole.insetBy(dx: 1, dy: 1), topLeft: .black, bottomRight: Win95.light)
            }
        }
        .accessibilityHidden(true)
    }

    private static func ring(_ context: inout GraphicsContext, _ r: CGRect, topLeft: Color, bottomRight: Color) {
        guard r.width > 1, r.height > 1 else { return }
        context.fill(Path(CGRect(x: r.minX, y: r.minY, width: r.width, height: 1)), with: .color(topLeft))
        context.fill(Path(CGRect(x: r.minX, y: r.minY, width: 1, height: r.height)), with: .color(topLeft))
        context.fill(Path(CGRect(x: r.minX, y: r.maxY - 1, width: r.width, height: 1)), with: .color(bottomRight))
        context.fill(Path(CGRect(x: r.maxX - 1, y: r.minY, width: 1, height: r.height)), with: .color(bottomRight))
    }
}

/// A raised silver button with black lettering; pressing sinks it and nudges the label.
private struct BevelButtonStyle: ButtonStyle {
    var minWidth: CGFloat = 0
    var minHeight: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        BevelButtonBody(configuration: configuration, minWidth: minWidth, minHeight: minHeight)
    }
}

private struct BevelButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let minWidth: CGFloat
    let minHeight: CGFloat
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let nudge: CGFloat = configuration.isPressed ? 1 : 0
        configuration.label
            .foregroundStyle(isEnabled ? Color.black : Win95.shadow)
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
            .frame(minWidth: minWidth, minHeight: minHeight)
            .offset(x: nudge, y: nudge)
            .background(Bevel(raised: !configuration.isPressed))
            .contentShape(Rectangle())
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

/// A window's title bar, with caption buttons that are only for show.
private struct TitleBar: View {
    let title: String

    var body: some View {
        HStack(spacing: 2) {
            Text(title)
                .font(.footnote.weight(.bold))
                .foregroundStyle(Color.white)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            ForEach(["minus", "square", "xmark"], id: \.self) { glyph in
                Image(systemName: glyph)
                    .font(.system(size: 8, weight: .black))
                    .foregroundStyle(Color.black)
                    .frame(width: 18, height: 16)
                    .background(Bevel())
                    .padding(.leading, glyph == "xmark" ? 2 : 0)
            }
            .accessibilityHidden(true)
        }
        .padding(.vertical, 3)
        .padding(.leading, 6)
        .padding(.trailing, 3)
        .background(Win95.navy)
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
            TitleBar(title: playing ? "Diple - [Playing]" : "Diple - [Paused]")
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
            // A picture set into the window: black behind it, a sunken edge around it.
            content
                .padding(2)
                .background(Bevel(raised: false, face: .black))
        }
    }
}
