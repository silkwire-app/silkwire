import SwiftUI
import AppKit

/// Workbench colors, from the redesign mockup's Midnight and Parchment tokens (Nov 21).
/// They follow the window's appearance like every other Silkwire color.
enum WB {
    private static func pair(_ dark: UInt32, _ light: UInt32, darkAlpha: Double = 1, lightAlpha: Double = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let hex = isDark ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                           blue: CGFloat(hex & 0xff) / 255, alpha: isDark ? darkAlpha : lightAlpha)
        })
    }
    @ThemeColor(\.card, light: 0xfcf9f3) static var surf
    @ThemeColor(\.dark.controlCard, light: 0xf1eadd) static var surf2
    @ThemeColor(\.dark.raised, light: 0xfffdf9) static var raise
    @ThemeColor(\.dark.hover, light: 0xe9e0cf) static var hover
    @ThemeColor(\.dark.field, light: 0xffffff) static var field
    @ThemeColor(\.border, light: 0xddd2bf) static var line
    @ThemeColor(\.dark.lineStrong, light: 0xc9bba3) static var line2
    @ThemeColor(\.dark.title, light: 0x221d18) static var ink
    @ThemeColor(\.dark.ink2, light: 0x4c443d) static var ink2
    @ThemeColor(\.secondaryInk, light: 0x635a51) static var ink3
    @ThemeColor(\.dark.link, light: 0x8a4416) static var acc
    static var accFill: Color { SettingsInk.primaryFill }
    static let accInk = Color.white
    @ThemeColor(\.dark.tint, light: 0x8a4416, darkAlpha: 0.16, lightAlpha: 0.10) static var accSoft
    @ThemeColor(\.dark.linkOutline, light: 0x8a4416, darkAlpha: 0.5, lightAlpha: 0.45) static var accLine
    /// The "you're up" row tint: accSoft at 70% over the raised fill.
    @ThemeColor(\.dark.tint, light: 0x8a4416, darkAlpha: 0.112, lightAlpha: 0.07) static var youTint
    static let brand = pair(0xe08a3c, 0xb4521a)
    static let ok = pair(0x5fd393, 0x1b6e3e)
    static let warn = pair(0xf2b25c, 0x8a5300)
    @ThemeColor(\.dark.focus, light: 0x2c58a8) static var focus
    static let scrim = pair(0x040308, 0x3c2d1e, darkAlpha: 0.62, lightAlpha: 0.28)
}

/// A teammate's round initial, as on the mockup: a tint of their color with a ring.
struct WorkbenchAvatar: View {
    let name: String
    var size: CGFloat = 20
    var body: some View {
        let color = SilkwireTheme.identity(name)
        Text(String(name.prefix(1)).uppercased())
            .font(.system(size: size * 0.45, weight: .semibold)).foregroundStyle(WB.ink)
            .frame(width: size, height: size)
            .background(Circle().fill(WB.surf)).background(Circle().fill(color.opacity(0.26)).padding(-0.5))
            .overlay(Circle().strokeBorder(color.opacity(0.7), lineWidth: 1.5))
            .accessibilityHidden(true)
    }
}

/// Six small stage pips: earlier ones dimmed, the current one filled and larger.
struct WorkbenchPips: View {
    let stage: Int
    /// The current stage's color. The drawer's rows pass plain ink (Polish 1: one accent at most).
    var tint: Color = WB.acc
    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<6, id: \.self) { index in
                if index == stage { Circle().fill(tint).frame(width: 8, height: 8) }
                else if index < stage { Circle().fill(WB.ink3).opacity(0.55).frame(width: 6, height: 6) }
                else { Circle().strokeBorder(WB.ink3, lineWidth: 1.3).frame(width: 6, height: 6) }
            }
        }.accessibilityHidden(true)
    }
}

/// High shows a flag tag in the warning color; Low a quiet tag; Normal nothing.
struct WorkbenchPriorityTag: View {
    let priority: FeaturePriority
    var body: some View {
        switch priority {
        case .normal: EmptyView()
        case .high, .low:
            let high = priority == .high
            HStack(spacing: 4) {
                if high { Image(systemName: "flag").font(.system(size: 10, weight: .semibold)) }
                Text(priority.rawValue)
            }
            .font(.system(size: 12)).foregroundStyle(high ? WB.warn : WB.ink2)
            .padding(.horizontal, 6).frame(height: 19)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(high ? WB.warn.opacity(0.55) : WB.line2))
            .accessibilityLabel(priority.rawValue + " priority")
        }
    }
}

/// The mockup's button family: plain (bordered), primary (accent fill, white text), ghost and link.
struct WorkbenchButtonStyle: ButtonStyle {
    enum Kind { case plain, primary, ghost, link }
    var kind: Kind = .plain
    var small = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        WorkbenchButtonBody(kind: kind, small: small, enabled: enabled, pressed: configuration.isPressed) { configuration.label }
    }
}
private struct WorkbenchButtonBody<Label: View>: View {
    let kind: WorkbenchButtonStyle.Kind
    let small: Bool
    let enabled: Bool
    let pressed: Bool
    @ViewBuilder let label: () -> Label
    @State private var hovering = false
    var body: some View {
        let fill: Color = switch kind {
        case .primary: WB.accFill
        case .plain: hovering ? WB.hover : WB.surf2
        case .ghost: hovering ? WB.hover : .clear
        case .link: .clear
        }
        let ink: Color = switch kind {
        case .primary: WB.accInk
        case .plain: WB.ink
        case .ghost: hovering ? WB.ink : WB.ink2
        case .link: WB.acc
        }
        HStack(spacing: 7) { label() }
            .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            .font(.system(size: small ? 13 : 13.5, weight: kind == .primary ? .medium : .regular))
            .foregroundStyle(ink)
            .padding(.horizontal, kind == .link ? 0 : kind == .ghost ? (small ? 7 : 9) : (small ? 9 : 12)).frame(height: small ? 27 : 31)
            .background(fill, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                if kind == .plain { RoundedRectangle(cornerRadius: 8).strokeBorder(WB.line2) }
            }
            .brightness(kind == .primary && (hovering || pressed) ? 0.06 : 0)
            .opacity(enabled ? (pressed ? 0.85 : 1) : 0.45)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

/// A keyboard hint inside a button, like "⌘↩" on Save work.
struct WorkbenchKey: View {
    let text: String
    var onAccent = false
    var body: some View {
        Text(text).font(.system(size: 12)).foregroundStyle(onAccent ? WB.accInk : WB.ink3)
            .padding(.horizontal, 5).frame(height: 18)
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(onAccent ? Color.white.opacity(0.4) : WB.line2))
    }
}

/// The Settings popup-button look: a field with the value on the left and ⌃⌄ on the right.
struct WorkbenchPopup<Options: View>: View {
    let label: String
    let value: String
    @ViewBuilder let options: () -> Options
    var body: some View {
        Menu(content: options) {
            HStack(spacing: 8) {
                Text(value).font(.system(size: 14)).foregroundStyle(WB.ink).lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(WB.ink3)
            }
            .padding(.leading, 10).padding(.trailing, 10).frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .frame(maxWidth: .infinity)
        .background(WB.field, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(WB.line2).allowsHitTesting(false))
        .accessibilityLabel(label).accessibilityValue(value)
    }
}

/// A two-state checkbox drawn like the mockup: an accent fill with a white tick when met.
struct WorkbenchCheckbox: View {
    let checked: Bool
    var size: CGFloat = 16
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4).fill(checked ? WB.accFill : WB.field)
            RoundedRectangle(cornerRadius: 4).strokeBorder(checked ? WB.accFill : WB.ink3, lineWidth: 1.6)
            if checked { Image(systemName: "checkmark").font(.system(size: size * 0.62, weight: .bold)).foregroundStyle(WB.accInk) }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

extension Font {
    static func wb(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight) }
}
