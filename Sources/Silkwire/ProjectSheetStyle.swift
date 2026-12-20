import SwiftUI

// Create Project and Project Settings, drawn with onboarding's own pieces (first-project-folder-1,
// round 2): SetupColors for surfaces, borders and text, the setup buttons, onboarding's serif title,
// the theme's focus ring (WB.focus, as the Workbench draws it) and Phosphor's existing glow.
// Nothing here has colors of its own, so Midnight, Parchment and Phosphor all follow the theme.

enum ProjectSheet {
    static func title(_ text: String) -> some View {
        Text(text).font(.system(size: 26, weight: .medium, design: .serif)).foregroundStyle(SetupColors.text)
            .modifier(ThemeGlow(radius: 4))
    }
    static func label(_ text: String) -> some View {
        Text(text).font(.system(size: 14, weight: .semibold)).foregroundStyle(SetupColors.text)
    }
    static func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12.5)).foregroundStyle(SetupColors.text3).fixedSize(horizontal: false, vertical: true)
    }
    static func problem(_ text: String) -> some View {
        Text(text).font(.system(size: 12.5)).foregroundStyle(SetupColors.warn).fixedSize(horizontal: false, vertical: true)
    }
}

/// The glow the terminal prompt and Phosphor's toolbar lines already use: the theme's own
/// strength (Phosphor 0.55, others 0), only in dark, and off with Reduce Transparency or
/// Increase Contrast, exactly as there.
struct ThemeGlow: ViewModifier {
    var color: Color = SilkwireTheme.accent
    var radius: CGFloat = 5
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let strength = scheme == .dark && !reduceTransparency && contrast != .increased ? AppearanceFollow.shared.darkPalette.dark.glow : 0
        content.shadow(color: color.opacity(strength), radius: radius)
    }
}

/// An onboarding field (card fill, line2 border) with the theme's focus ring while it's being typed in.
struct ProjectSheetField: ViewModifier {
    let focused: Bool
    var radius: CGFloat = 10
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        content
            .textFieldStyle(.plain).font(.system(size: 15)).foregroundStyle(SetupColors.text)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(SetupColors.card, in: shape)
            .overlay(shape.stroke(SetupColors.line2))
            .overlay {
                if focused {
                    shape.strokeBorder(WB.focus, lineWidth: 2).padding(-2).modifier(ThemeGlow(color: WB.focus)).allowsHitTesting(false)
                }
            }
    }
}

/// An onboarding card: a group of related settings on the card surface with a hairline border.
struct ProjectSheetCard: ViewModifier {
    var emphasized = false
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        content
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(SetupColors.card, in: shape)
            .overlay(shape.stroke(emphasized ? SetupColors.accent.opacity(0.75) : SetupColors.line, lineWidth: emphasized ? 1.5 : 1)
                .modifier(ThemeGlow(color: SetupColors.accent, radius: emphasized ? 4 : 0)).allowsHitTesting(false))
    }
}
