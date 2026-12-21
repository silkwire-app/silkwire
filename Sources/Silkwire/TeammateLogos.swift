import AppKit
import SwiftUI

/// Teammates' company marks (Settings › Teammates and the room's Team panel), in full official
/// color, exactly as each company supplies them (Jason, Nov 22: never recolor a logo). The files
/// are bundled byte for byte (TeammateLogoData; originals, sources and terms in
/// ~/Projects/silkwire/assets/logos/<company>/):
/// - Claude: Anthropic's Claude spark in Clay, the only color it is supplied in.
/// - Codex: OpenAI's Blossom, supplied only in black and in white: the white file on Midnight,
///   the black file on Parchment (choosing a supplied file, never a color change).
/// - Eve and Hedy: OpenClaw's lobster mascot, the official file (red gradient, dark eyes).
/// - Grok: the Grok Singularity mark from SpaceXSI's kit, supplied in white and in black: the white
///   file on Midnight, the black file on Parchment. Its diagonal tips reach the file's corners, so it
///   is drawn small enough that the round tile never clips them.
/// When a mark is hard to see, only the neutral tile behind it changes, never the mark: each
/// mark's outer colors keep at least 3:1 contrast with its tile in both themes (WCAG non-text).
/// The logo is identity, never status: the tile is neutral, carries no badge, and the room status
/// is always its own labeled marker beside the name.
enum TeammateLogo: Equatable, CaseIterable {
    case openClaw, claude, openAI, grok

    static func forAgent(_ agent: String) -> TeammateLogo? {
        switch TeammateDirectory.provider(agent) {
        case "OpenClaw": return .openClaw
        case "Anthropic": return .claude
        case "OpenAI": return .openAI
        case "xAI", "SpaceXSI": return .grok
        default: return nil
        }
    }

    /// The bundled file: always as supplied.
    func file(dark: Bool) -> (file: String, sha256: String, base64: String) {
        switch self {
        case .openClaw: return TeammateLogoData.openClawLobster
        case .claude: return TeammateLogoData.claudeSpark
        case .openAI: return dark ? TeammateLogoData.openAIWhite : TeammateLogoData.openAIBlack
        case .grok: return dark ? TeammateLogoData.grokWhite : TeammateLogoData.grokBlack
        }
    }

    /// The supplied colors at the mark's outer edge: what the tile must stand apart from.
    func edgeColors(dark: Bool) -> [UInt32] {
        switch self {
        case .openClaw: return [0xff4d4d, 0x991b1b]   // the lobster's gradient, light and dark ends
        case .claude: return [0xd97757]               // Clay
        case .openAI: return [dark ? 0xffffff : 0x000000]
        case .grok: return [dark ? 0xffffff : 0x0a0a0a]
        }
    }

    /// The neutral tile behind the mark. The theme's own raised tile when the mark reads on it;
    /// otherwise a plain neutral that does (Slate for the Clay spark on Parchment, white for the
    /// red lobster in both themes).
    func tile(dark: Bool) -> UInt32 {
        switch self {
        case .claude: return dark ? Self.midnightTile : 0x141413
        case .openClaw: return 0xffffff
        case .openAI, .grok: return dark ? Self.midnightTile : Self.parchmentTile
        }
    }
    /// Midnight: the palette's card (Nov 29), the same raised fill as Settings controls.
    static let midnightTile: UInt32 = 0x211e2c, parchmentTile: UInt32 = 0xf1eadd

    /// How much of the circle the drawn file covers (the Blossom file has wide built-in margins).
    var scale: CGFloat {
        switch self { case .openClaw: return 0.68; case .claude: return 0.58; case .openAI: return 1.0; case .grok: return 0.58 }
    }
    /// The same for an avatar that fills more of its circle (the replying pill): each mark's farthest
    /// tip still ends inside the circle's own thin ring.
    var snugScale: CGFloat {
        switch self { case .openClaw: return 0.80; case .claude: return 0.74; case .openAI: return 1.55; case .grok: return 0.62 }
    }
    /// How far the mark reaches from the file's center, as a share of half the file's width
    /// (1.0 = touches the middle of an edge; 1.414 = reaches a corner, like Grok's diagonal tips).
    /// Drawn reach = reach × scale; it must stay inside the round tile with room to spare.
    var reach: CGFloat {
        switch self { case .openClaw: return 1.0; case .claude: return 1.0; case .openAI: return 0.75; case .grok: return 1.414 }
    }

    /// WCAG contrast ratio between two sRGB colors.
    static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        func luminance(_ hex: UInt32) -> Double {
            func channel(_ value: UInt32) -> Double { let c = Double(value) / 255; return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            return 0.2126 * channel((hex >> 16) & 0xff) + 0.7152 * channel((hex >> 8) & 0xff) + 0.0722 * channel(hex & 0xff)
        }
        let x = luminance(a), y = luminance(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
    /// The weakest contrast between the mark's edge and its tile.
    func tileContrast(dark: Bool) -> Double { edgeColors(dark: dark).map { Self.contrast($0, tile(dark: dark)) }.min() ?? 0 }

    private static var cache: [String: NSImage] = [:]
    @MainActor func image(dark: Bool) -> NSImage? {
        let source = file(dark: dark)
        if let image = Self.cache[source.file] { return image }
        guard let data = Data(base64Encoded: source.base64), let image = NSImage(data: data) else { return nil }
        image.isTemplate = false
        Self.cache[source.file] = image
        return image
    }
}

extension Color {
    init(rgb hex: UInt32) { self.init(.sRGB, red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255) }
}

/// A teammate's avatar, the same everywhere: chat, sidebar, Team panel, Teammates and onboarding
/// (Polish 4). In order:
/// 1. the picture chosen for this teammate on its Teammates page (TeammateAvatarPictures);
/// 2. the company mark as the whole avatar, on its neutral tile;
/// 3. the letter avatar, only when there's neither.
/// No corner badge: the mark IS the avatar. Decorative for VoiceOver: the name is always beside it.
struct TeammateLogoAvatar: View {
    let agent: String
    /// The letter avatar's name when there's no picture and no mark (the seat's name otherwise).
    var name: String? = nil
    var size: CGFloat = 40
    /// The mark fills more of its circle; the circle and its ring stay as they are.
    var snug = false
    /// The Permissions row mark (the Dec 1 sketch). Kept off AgentWebAccess's source so that
    /// file does not grow a 26 pt page title.
    static let settingsRow: CGFloat = 26
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var pictures = TeammateAvatarPictures.shared
    var body: some View {
        let dark = scheme == .dark
        Group {
            if let picture = pictures.picture(agent) {
                Image(nsImage: picture)
                    .resizable().interpolation(.high).scaledToFill()
                    .frame(width: size, height: size).clipShape(Circle())
                    .overlay(Circle().strokeBorder(SettingsInk.line2, lineWidth: size > 50 ? 1.5 : 1))
            } else if let logo = TeammateLogo.forAgent(agent), let image = logo.image(dark: dark) {
                Image(nsImage: image)
                    .resizable().renderingMode(.original).interpolation(.high).scaledToFit()
                    .frame(width: size * (snug ? logo.snugScale : logo.scale), height: size * (snug ? logo.snugScale : logo.scale))
                    .frame(width: size, height: size)
                    .background(Color(rgb: logo.tile(dark: dark)), in: Circle())
                    .overlay(Circle().strokeBorder(SettingsInk.line2, lineWidth: size > 50 ? 1.5 : 1))
            } else {
                TeammateAvatar(name: name ?? names[agent] ?? agent, size: size, snug: snug)
            }
        }
        .accessibilityHidden(true)
    }
}
