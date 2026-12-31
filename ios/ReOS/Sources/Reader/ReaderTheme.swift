import SwiftUI

/// The Mac app's four themes (src/app.css).
enum ReaderTheme: String, CaseIterable, Identifiable {
    case dracula, dark, light, solarized
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    var isDark: Bool { self == .dracula || self == .dark }

    private func pick(_ dracula: Color, _ dark: Color, _ light: Color, _ solarized: Color) -> Color {
        switch self {
        case .dracula: return dracula
        case .dark: return dark
        case .light: return light
        case .solarized: return solarized
        }
    }

    var bg: Color { pick(.hsl(222, 24, 4), .hsl(0, 0, 5), .hsl(220, 14, 96), .hsl(44, 87, 94)) }
    var glow: Color { pick(.hsl(220, 30, 8), .hsl(0, 0, 10), .hsl(0, 0, 100), .hsl(44, 87, 98)) }
    var card: Color { pick(.hsl(222, 16, 8), .hsl(0, 0, 8), .hsl(0, 0, 100), .hsl(46, 42, 91)) }
    var fg: Color { pick(.hsl(210, 17, 92), .hsl(0, 0, 92), .hsl(222, 24, 12), .hsl(192, 81, 14)) }
    var muted: Color { pick(.hsl(222, 14, 12), .hsl(0, 0, 12), .hsl(220, 14, 92), .hsl(46, 42, 86)) }
    var mutedFg: Color { pick(.hsl(220, 10, 58), .hsl(0, 0, 58), .hsl(220, 9, 40), .hsl(196, 16, 36)) }
    var border: Color { pick(.hsl(220, 12, 18), .hsl(0, 0, 18), .hsl(220, 13, 86), .hsl(46, 25, 75)) }
    var accent: Color { pick(.hsl(210, 80, 62), .hsl(210, 80, 62), .hsl(210, 80, 42), .hsl(18, 80, 38)) }
    var amber: Color { isDark ? Color(red: 0.96, green: 0.62, blue: 0.04) : Color(red: 0.56, green: 0.33, blue: 0) }
    var red: Color { isDark ? .hsl(0, 70, 65) : .hsl(1, 71, 42) }
}

extension Color {
    static func hsl(_ h: Double, _ s: Double, _ l: Double) -> Color {
        let s = s / 100, l = l / 100
        let v = l + s * min(l, 1 - l)
        return Color(hue: h / 360, saturation: v == 0 ? 0 : 2 * (1 - l / v), brightness: v)
    }
}

private struct ThemeKey: EnvironmentKey { static let defaultValue = ReaderTheme.dracula }
extension EnvironmentValues {
    var theme: ReaderTheme {
        get { self[ThemeKey.self] }
        set { self[ThemeKey.self] = newValue }
    }
}

struct PanelStyle: ViewModifier {
    @Environment(\.theme) private var theme
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 17, style: .continuous)
        content.background(theme.card, in: shape).clipShape(shape).overlay(shape.strokeBorder(theme.border.opacity(0.8)))
    }
}

struct OutlineStyle: ViewModifier {
    @Environment(\.theme) private var theme
    var radius: CGFloat = 11
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.clipShape(shape).overlay(shape.strokeBorder(theme.border)).contentShape(shape)
    }
}

extension View {
    func panel() -> some View { modifier(PanelStyle()) }
    func outlined(_ radius: CGFloat = 11) -> some View { modifier(OutlineStyle(radius: radius)) }
}

/// Square 44pt icon button of the rail and toolbars.
struct IconButton: View {
    @Environment(\.theme) private var theme
    enum Look { case plain, selected, on }
    let icon: String
    let label: String
    var look = Look.plain
    var badge = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17))
                .foregroundStyle(look == .on ? theme.accent : look == .selected ? theme.fg : theme.mutedFg)
                .frame(width: 44, height: 44)
                .background(look == .on ? theme.accent.opacity(0.15) : look == .selected ? theme.muted : .clear,
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    if badge { Circle().fill(theme.red).frame(width: 7, height: 7).padding(7) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(look == .plain ? [] : .isSelected)
        .hoverEffect(.highlight)
    }
}

/// Segmented control in the Mac app's style.
struct Segments<Value: Hashable>: View {
    @Environment(\.theme) private var theme
    let options: [(value: Value, label: String, icon: String?)]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { option in
                let on = option.value == selection
                Button { selection = option.value } label: {
                    HStack(spacing: 7) {
                        if let icon = option.icon { Image(systemName: icon).font(.system(size: 14)) }
                        Text(option.label).font(.system(size: 14, weight: .medium))
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .foregroundStyle(on ? theme.accent : theme.mutedFg)
                    .background(on ? theme.accent.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(theme.bg.opacity(0.4))
        .outlined()
    }
}

struct SectionLabel: View {
    @Environment(\.theme) private var theme
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased()).font(.system(size: 12, weight: .semibold)).kerning(0.8).foregroundStyle(theme.mutedFg)
            .accessibilityAddTraits(.isHeader)
    }
}

struct StatusDot: View {
    @Environment(\.theme) private var theme
    let status: String
    var body: some View {
        Circle().fill(color).frame(width: 7, height: 7).accessibilityLabel(status)
    }
    private var color: Color {
        switch status {
        case "reading", "paused": return .hsl(45, 93, 47)
        case "read": return .hsl(142, 71, 45)
        case "skimmed": return .hsl(199, 89, 48)
        case "active": return theme.accent
        default: return theme.mutedFg.opacity(0.5)
        }
    }
}

struct Badge: View {
    let text: String
    var body: some View { Text(text).font(.system(size: 12, design: .monospaced)).padding(.horizontal, 8).padding(.vertical, 3).outlined(7) }
}

struct Stars: View {
    @Environment(\.theme) private var theme
    let rating: Int
    var body: some View {
        Text(String(repeating: "★", count: rating) + String(repeating: "☆", count: 5 - rating))
            .font(.system(size: 13)).foregroundStyle(theme.amber).accessibilityLabel("Rated \(rating) of 5")
    }
}
