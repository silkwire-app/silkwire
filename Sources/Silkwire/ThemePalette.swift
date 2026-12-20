import AppKit
import SwiftUI
import Observation

// The palette holds sRGB values for contrast checks. ThemeColor binds SwiftUI views to
// a palette role. AppKit gets the corresponding dynamic NSColor through adaptive().

struct ThemeRGB: Equatable {
    let red: Double
    let green: Double
    let blue: Double

    var color: Color { Color(red: red, green: green, blue: blue) }
    // Mixes toward another color: 0 keeps this color, 1 becomes the other.
    func mixed(with other: ThemeRGB, amount: Double) -> ThemeRGB {
        let t = min(max(amount, 0), 1)
        return ThemeRGB(red: red + (other.red - red) * t, green: green + (other.green - green) * t, blue: blue + (other.blue - blue) * t)
    }
    func nsColor(alpha: Double = 1) -> NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    // WCAG relative luminance (sRGB).
    var relativeLuminance: Double {
        func linear(_ channel: Double) -> Double {
            let c = min(max(channel, 0), 1)
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    // WCAG contrast ratio, 1...21. 4.5 is the usual bar for normal text.
    static func contrast(_ a: ThemeRGB, _ b: ThemeRGB) -> Double {
        let la = a.relativeLuminance, lb = b.relativeLuminance
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}

struct ThemePalette: Equatable {
    let name: String
    let isLight: Bool
    let accent: ThemeRGB
    let sidebar: ThemeRGB
    // The lower end of the sidebar's gentle gradient.
    let sidebarFloor: ThemeRGB
    let surface: ThemeRGB
    let card: ThemeRGB
    let window: ThemeRGB
    let ink: ThemeRGB
    let secondaryInk: ThemeRGB
    // Hairlines are the ink color at low opacity.
    let lineOpacity: Double
    // Faint panels (cards, chips, rows) are the ink color at the requested opacity times this.
    let washStrength: Double
    // Recessed areas such as the composer and code blocks: the well color at the
    // requested opacity times this strength.
    let well: ThemeRGB
    let wellStrength: Double
    let jasonBubble: ThemeRGB
    let identities: [String: ThemeRGB]
    let projectBlue: ThemeRGB
    // The two dark appearances share these roles. Light contexts retain their own
    // paper, grouped Settings and setup colors through ThemeColor's light override.
    var dark: DarkRoles = .midnight

    struct DarkRoles: Equatable {
        let reading, raised, controlCard, accentCard, hover, field: ThemeRGB
        let line, lineStrong, fieldEdge, selected, selectedEdge: ThemeRGB
        let title, readingInk, ink2, sectionTitle, link: ThemeRGB
        let primaryFill, sendFill, sendInk, tint, focus, question: ThemeRGB
        let linkOutline, setupAccent, setupInk, setupSoft: ThemeRGB
        var permissionFill = ThemeRGB(hex: 0x8f41fa)
        var usesAccentControls = false
        var chipTint: Double? = nil
        var terminalPrompt: String? = nil
        var glow: Double = 0
        /// The person's own message text: brighter than teammates' `readingInk` (Beta 16 polish).
        var userInk = ThemeRGB(hex: 0xffffff)

        static let midnight = DarkRoles(
            reading: Midnight.reading, raised: Midnight.raised, controlCard: Midnight.card, accentCard: Midnight.accentCard,
            hover: Midnight.hover, field: Midnight.field, line: Midnight.line, lineStrong: Midnight.lineStrong,
            fieldEdge: Midnight.fieldEdge, selected: Midnight.selected, selectedEdge: Midnight.selectedEdge,
            title: Midnight.ink, readingInk: Midnight.readingInk, ink2: Midnight.ink2,
            sectionTitle: Midnight.sectionTitle, link: Midnight.link,
            primaryFill: ThemeRGB(hex: 0x6f4fe6), sendFill: ThemeRGB(red: 0.61, green: 0.32, blue: 1),
            sendInk: ThemeRGB(hex: 0xffffff), tint: ThemeRGB(hex: 0x8d6bff), focus: ThemeRGB(hex: 0xd2c6ff), question: ThemeRGB(hex: 0xa597d6),
            linkOutline: ThemeRGB(hex: 0xb9a6ff), setupAccent: ThemeRGB(hex: 0xa891fa), setupInk: ThemeRGB(hex: 0x17121f), setupSoft: ThemeRGB(hex: 0x2c2640)
        )
    }

    var colorScheme: ColorScheme { isLight ? .light : .dark }
    /// A stored author, a display name or a seat ID, resolved to its seat's color.
    func identity(_ name: String) -> ThemeRGB { identity(seat: Self.seatKey(name)) }
    func identity(seat: String) -> ThemeRGB { identities[seat] ?? remoteIdentity(seat) ?? ink }
    /// The seat ID behind a name: `user` for the person, a seat ID for a teammate (across
    /// renames), else the text itself (Silkwire, Builder: ink).
    static func seatKey(_ name: String) -> String { TeammateAuthors.seat(for: name) ?? name }
    /// Remote seats: the first keeps the ink it always had; each further one gets its own hue,
    /// so two seats from one provider never share a color.
    func remoteIdentity(_ seat: String) -> ThemeRGB? {
        guard let index = RemoteOpenClawCatalog.records.firstIndex(where: { $0.agent == seat }), index > 0 else { return nil }
        let hues: [ThemeRGB] = isLight
            ? [ThemeRGB(red: 0.478, green: 0.333, blue: 0.098), ThemeRGB(red: 0.161, green: 0.420, blue: 0.180), ThemeRGB(red: 0.600, green: 0.165, blue: 0.333), ThemeRGB(red: 0.333, green: 0.333, blue: 0.600)]
            : [ThemeRGB(hex: 0xe5c07b), ThemeRGB(hex: 0x98c379), ThemeRGB(hex: 0xe58fb4), ThemeRGB(hex: 0xa9a9f0)]
        return hues[(index - 1) % hues.count]
    }
    // A solid grey step for metallic gradients: Midnight keeps the classic
    // Color(white:) greys; Parchment moves from paper toward ink by the same amount.
    func shade(_ white: Double) -> ThemeRGB {
        isLight ? surface.mixed(with: ink, amount: white) : ThemeRGB(red: white, green: white, blue: white)
    }

    // Midnight blue (Jason, Nov 29): the blue-black palette sampled from Claude.app's reference
    // screenshots (Future-and-Alexandria-Redesign/goal-screenshots). Every value comes from
    // `Midnight` below, the one table every Midnight surface reads.
    static let midnight = ThemePalette(
        name: "Midnight",
        isLight: false,
        accent: Midnight.accent,
        sidebar: Midnight.sidebar,
        sidebarFloor: Midnight.sidebar,
        surface: Midnight.base,
        card: Midnight.panel,
        window: Midnight.frame,
        ink: ThemeRGB(red: 1, green: 1, blue: 1),
        secondaryInk: Midnight.muted,
        lineOpacity: 0.075,
        washStrength: 1,
        well: ThemeRGB(red: 0, green: 0, blue: 0),
        wellStrength: 1,
        jasonBubble: Midnight.card,
        identities: [
            // Keyed by seat ID (first-day tidy): a renamed seat keeps its color.
            "user": ThemeRGB(red: 0.84, green: 0.87, blue: 0.94),
            "eve": ThemeRGB(hex: 0xb5a8f9),
            "claude": ThemeRGB(hex: 0xe4a97a),
            "codex": ThemeRGB(red: 0.43, green: 0.84, blue: 0.78),
            "grok": ThemeRGB(hex: 0x93aef9)
        ],
        projectBlue: ThemeRGB(red: 0.51, green: 0.73, blue: 1)
    )

    /// The Midnight palette (Jason, Nov 29). One table for rooms, the sidebar, Alexandria,
    /// Future, Workbench, onboarding and every Settings page. Each role names the reference
    /// screenshot it was sampled from; three were adjusted so text, selection and focus stay
    /// at least as readable as before (see each note). Parchment and Light never read these.
    enum Midnight {
        /// Polish 1 (Nov 30): three versions of the panel layers for Jason to pick from. The
        /// current palette ships as the default; the other two keep each layer's brightness
        /// (relative luminance within 0.0007) and turn its hue toward blue, so every contrast
        /// check stays where it was. Chosen once at launch from a hidden preference
        /// (`silkwire.midnight.variant` = current, bluer or bluest); no Settings control yet.
        enum Variant: String, CaseIterable { case current, bluer, bluest }
        static let variantKey = "silkwire.midnight.variant"
        /// The lighter section titles ("Agents", "Rooms", Settings' group names), a separate switch.
        static let lighterTitlesKey = "silkwire.midnight.lighterTitles"
        static let variant = Variant(rawValue: SilkwireDefaults.store.string(forKey: variantKey) ?? "") ?? .current
        static let lighterTitles = SilkwireDefaults.store.bool(forKey: lighterTitlesKey)
        /// Each panel layer in the three variants, in `Variant.allCases` order (current, bluer, bluest).
        static let variantLayers: [String: [UInt32]] = [
            "frame": [0x121019, 0x0f101d, 0x0c111d],
            "sidebar": [0x131119, 0x11121c, 0x0e121c],
            "base": [0x0f0e15, 0x0e0e18, 0x0b0f18],
            "reading": [0x141219, 0x12121c, 0x0f131c],
            "panel": [0x191722, 0x161726, 0x131826],
            "raised": [0x1d1a27, 0x191a2c, 0x151b2e],
            "card": [0x211e2c, 0x1d1f31, 0x191f33],
            "hover": [0x262233, 0x212239, 0x1c233b],
            "field": [0x0c0b11, 0x0b0b13, 0x090c14],
            "line": [0x2c2938, 0x282a3d, 0x242a3f],
            "lineStrong": [0x3b3749, 0x36374f, 0x2d3955]
        ]
        private static func layer(_ role: String) -> ThemeRGB {
            ThemeRGB(hex: variantLayers[role]![Variant.allCases.firstIndex(of: variant)!])
        }
        /// Window frame and title bar. 14-quote-3-in-the-draft (title bar).
        static let frame = layer("frame")
        /// Room sidebar, Settings sidebar, the right-hand rail. 14-quote-3 (sidebar).
        static let sidebar = layer("sidebar")
        /// The base behind the room columns, the toolbar strip, every Settings page. 14-quote-3 (toolbar strip).
        static let base = layer("base")
        /// Alexandria's reading page: the pane nearest black. 14-quote-3 (Alexandria page).
        static let reading = layer("reading")
        /// Room columns and drawers (Future, Workbench), Settings cards. 14-quote-3 (Collaboration column), 16-future-drawer (drawer).
        static let panel = layer("panel")
        /// Raised rows: Future ideas, Alexandria tiles, Workbench cards. 16-future-drawer (idea rows).
        static let raised = layer("raised")
        /// Message cards, chips, raised Settings controls. 14-quote-3 (message cards).
        static let card = layer("card")
        /// The North Stars card: a card with a trace of the accent. 16-future-drawer (North Stars).
        static let accentCard = ThemeRGB(hex: 0x241f37)
        /// Hover on rows and cards. From the Workbench mockup tokens (no hover in the screenshots).
        static let hover = layer("hover")
        /// Recessed fields: composer, search, text fields. 14-quote-3 (composer, search field).
        static let field = layer("field")
        /// Borders and dividers. 14-quote-3 (sidebar divider, column and card edges, title bar line).
        static let line = layer("line")
        /// Stronger edges: field outlines, secondary buttons. Reference screenshots' field outlines.
        static let lineStrong = layer("lineStrong")
        /// Workbench edit-field outline: kept from before (not in the references), so fields keep their edge.
        static let fieldEdge = ThemeRGB(hex: 0x4b4753)
        /// The selected row. Sampled #261f3d (14-quote-3: selected Collaboration room, selected rail
        /// button), darkened 6% to #241d39 so a selected room's white title keeps its old 16:1. The
        /// edge below makes the row easier to find than the old fill alone.
        static let selected = ThemeRGB(hex: 0x241d39)
        /// The selected row's edge. Sampled #70629e (14-quote-3) is only 3.5:1 on the sidebar; adjusted
        /// to Settings' existing #8d77d9 (5.2:1) so selection is never harder to see than before.
        static let selectedEdge = ThemeRGB(hex: 0x8d77d9)
        /// Main text. 14-quote-3 (message and room titles).
        static let ink = ThemeRGB(hex: 0xecebf1)
        /// Long-form reading text. 14-quote-3 (Alexandria body).
        static let readingInk = ThemeRGB(hex: 0xe3e1ea)
        /// Secondary text. 14-quote-3 ("All replies received.", quote notice).
        static let ink2 = ThemeRGB(hex: 0xbdbccb)
        /// Muted labels. Sampled #9d9cad (14-quote-3: "Saved on this Mac", times, placeholders) is
        /// darker than before on the new, lighter cards; lifted toward the main text to #aeadbb so every
        /// muted label is at least as readable as before (7.9:1 on columns, 7.3:1 on the North Stars card).
        static let muted = ThemeRGB(hex: 0xaeadbb)
        /// Links. Sampled #b9a6ff (14-quote-3: composer focus ring, "Collaboration" title), one step
        /// lighter (#b9a7ff) so Settings links keep their old contrast on the new cards.
        static let link = ThemeRGB(hex: 0xb9a7ff)
        /// Section titles in the sidebars: the muted label color, or (the lighter variant) a step
        /// below the main text.
        static let sectionTitle = lighterTitles ? ThemeRGB(hex: 0xdcdbe6) : muted
        /// Silkwire's purple accent and keyboard focus. The references' focus purple (#b9a6ff) is a
        /// lighter lavender; Silkwire keeps its own purple (#b391fc), lifted 4% toward white to #b696fc
        /// so focus rings and accent text keep at least their old contrast on the lighter panels.
        static let accent = ThemeRGB(hex: 0xb696fc)
        /// Every role, for checks.
        static let roles: [(String, ThemeRGB)] = [("frame", frame), ("sidebar", sidebar), ("base", base), ("reading", reading), ("panel", panel), ("raised", raised),
                                                  ("card", card), ("accentCard", accentCard), ("hover", hover), ("field", field), ("line", line), ("lineStrong", lineStrong),
                                                  ("fieldEdge", fieldEdge), ("selected", selected), ("selectedEdge", selectedEdge), ("ink", ink), ("readingInk", readingInk),
                                                  ("ink2", ink2), ("muted", muted), ("link", link), ("accent", accent)]
    }

    // Phosphor. The brightest green is for the beam and focus. Body copy is
    // less saturated, and teammate names keep distinct hues on green-black glass.
    // Beta 17: the three near-blacks (surface, well, field) are a very slightly green black, the
    // way Midnight's dark is blue. They stay the darkest layers, in the same order as before.
    static let phosphor = ThemePalette(
        name: "Phosphor", isLight: false,
        accent: ThemeRGB(hex: 0x65ff93),
        sidebar: ThemeRGB(hex: 0x07140f), sidebarFloor: ThemeRGB(hex: 0x050e0b),
        surface: ThemeRGB(hex: 0x040e09), card: ThemeRGB(hex: 0x0a1b13),
        window: ThemeRGB(hex: 0x06110c),
        ink: ThemeRGB(hex: 0xdaffe0), secondaryInk: ThemeRGB(hex: 0x93bca2),
        lineOpacity: 0.1, washStrength: 1, well: ThemeRGB(hex: 0x000803), wellStrength: 1,
        jasonBubble: ThemeRGB(hex: 0x0c261a),
        identities: [
            "user": ThemeRGB(hex: 0xd6ffdc), "eve": ThemeRGB(hex: 0xc5b5ff),
            "claude": ThemeRGB(hex: 0xffc382), "codex": ThemeRGB(hex: 0x60efcf),
            "grok": ThemeRGB(hex: 0x91caff)
        ],
        projectBlue: ThemeRGB(hex: 0x8cd8ff),
        dark: DarkRoles(
            reading: ThemeRGB(hex: 0x07150e), raised: ThemeRGB(hex: 0x0e2319), controlCard: ThemeRGB(hex: 0x123423),
            accentCard: ThemeRGB(hex: 0x113521), hover: ThemeRGB(hex: 0x173d2a),
            field: ThemeRGB(hex: 0x030b07), line: ThemeRGB(hex: 0x214533),
            lineStrong: ThemeRGB(hex: 0x37694b), fieldEdge: ThemeRGB(hex: 0x4b865f),
            selected: ThemeRGB(hex: 0x104327), selectedEdge: ThemeRGB(hex: 0x50e982),
            title: ThemeRGB(hex: 0xdaffe0), readingInk: ThemeRGB(hex: 0xbdeeca),
            ink2: ThemeRGB(hex: 0xaad7b7), sectionTitle: ThemeRGB(hex: 0x91dfaa),
            link: ThemeRGB(hex: 0x81ffac), primaryFill: ThemeRGB(hex: 0x116b3b),
            sendFill: ThemeRGB(hex: 0x65ff93), sendInk: ThemeRGB(hex: 0x031109), tint: ThemeRGB(hex: 0x55ee86),
            focus: ThemeRGB(hex: 0xabffbf), question: ThemeRGB(hex: 0x93deac),
            linkOutline: ThemeRGB(hex: 0x81ffac), setupAccent: ThemeRGB(hex: 0x65ff93), setupInk: ThemeRGB(hex: 0x031109),
            setupSoft: ThemeRGB(hex: 0x123423),
            permissionFill: ThemeRGB(hex: 0x116b3b), usesAccentControls: true,
            chipTint: 0.14, terminalPrompt: "Shall we play a game?", glow: 0.55,
            userInk: ThemeRGB(hex: 0xf0fff2)
        )
    )

    // Parchment: warm paper, lighter cards, deep ink, copper accent, and each
    // teammate's color deepened so it reads on paper.
    static let parchment = ThemePalette(
        name: "Parchment",
        isLight: true,
        accent: ThemeRGB(red: 0.565, green: 0.282, blue: 0.102),      // copper
        sidebar: ThemeRGB(red: 0.918, green: 0.875, blue: 0.784),     // folder edge
        sidebarFloor: ThemeRGB(red: 0.906, green: 0.863, blue: 0.769),
        surface: ThemeRGB(red: 0.937, green: 0.902, blue: 0.824),     // parchment
        card: ThemeRGB(red: 0.973, green: 0.949, blue: 0.894),        // fresh sheet
        window: ThemeRGB(red: 0.937, green: 0.902, blue: 0.824),
        ink: ThemeRGB(red: 0.169, green: 0.129, blue: 0.094),         // deep ink
        secondaryInk: ThemeRGB(red: 0.420, green: 0.353, blue: 0.278),
        lineOpacity: 0.22,
        washStrength: 1.6,
        well: ThemeRGB(red: 0.169, green: 0.129, blue: 0.094),
        wellStrength: 0.3,
        jasonBubble: ThemeRGB(red: 0.914, green: 0.902, blue: 0.871), // slate-tinted sheet
        identities: [
            "user": ThemeRGB(red: 0.243, green: 0.290, blue: 0.369),  // slate
            "eve": ThemeRGB(red: 0.416, green: 0.247, blue: 0.710),    // plum
            "claude": ThemeRGB(red: 0.600, green: 0.255, blue: 0.098), // terracotta
            "codex": ThemeRGB(red: 0.110, green: 0.400, blue: 0.373),  // deep teal
            "grok": ThemeRGB(red: 0.173, green: 0.369, blue: 0.620)    // deep blue
        ],
        projectBlue: ThemeRGB(red: 0.173, green: 0.369, blue: 0.620)
    )

    // Capture the dark palette when creating a color. AppKit can resolve that color
    // later, even off the main thread, without consulting defaults or mutable UI state.
    static func adaptive(_ pick: (ThemePalette) -> ThemeRGB, alpha: (ThemePalette) -> Double = { _ in 1 },
                         dark: ThemePalette = AppearanceFollow.shared.darkPalette) -> NSColor {
        func resolve(_ palette: ThemePalette) -> NSColor {
            pick(palette).nsColor(alpha: min(max(alpha(palette), 0), 1))
        }
        let night = resolve(dark), day = resolve(.parchment)
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? night : day
        }
    }
}

/// A shared SwiftUI color selector. Cache a dynamic color per dark palette. Reading
/// the observable choice in a view's body invalidates that view even when both choices
/// are Dark Aqua. No view identity or editor state has to change to repaint.
@propertyWrapper struct ThemeColor {
    private let colors: [ThemeChoice: Color]

    init(_ pick: (ThemePalette) -> ThemeRGB, alpha: (ThemePalette) -> Double = { _ in 1 }) {
        let choices = ThemeChoice.allCases.filter { $0.appearanceName == .darkAqua }
        colors = Dictionary(uniqueKeysWithValues: choices.map { choice in
            (choice, Color(nsColor: ThemePalette.adaptive(pick, alpha: alpha, dark: choice.palette(systemIsDark: true))))
        })
    }

    init(_ role: KeyPath<ThemePalette, ThemeRGB>, light: UInt32, darkAlpha: Double = 1, lightAlpha: Double = 1) {
        self.init({ $0.isLight ? ThemeRGB(hex: light) : $0[keyPath: role] },
                  alpha: { $0.isLight ? lightAlpha : darkAlpha })
    }

    var wrappedValue: Color { colors[AppearanceFollow.shared.darkChoice]! }
}

enum ThemeChoice: String, CaseIterable, Identifiable {
    case midnight, parchment, phosphor, system

    static let storageKey = "silkwire.appearance.theme"
    /// What @AppStorage reads when the key has never been written. Not a saved choice, and never written back.
    static let unsavedRaw = ""
    var id: String { rawValue }

    var title: String {
        switch self {
        case .midnight: return "Midnight"
        case .parchment: return "Parchment"
        case .phosphor: return "Phosphor"
        case .system: return "Match my Mac"
        }
    }

    /// A missing key follows the Mac. An unknown saved value keeps the Midnight fallback.
    static func decode(_ raw: String?) -> ThemeChoice {
        guard let raw, !raw.isEmpty else { return .system }
        return ThemeChoice(rawValue: raw) ?? .midnight
    }

    // Match my Mac uses Parchment in light mode and Midnight in dark mode.
    func palette(systemIsDark: Bool) -> ThemePalette {
        switch self {
        case .midnight: return .midnight
        case .parchment: return .parchment
        case .phosphor: return .phosphor
        case .system: return systemIsDark ? .midnight : .parchment
        }
    }

    /// The fixed appearance this choice names. Nil means Match my Mac: the Mac decides, and the
    /// window is then painted with that concrete appearance so the title bar and the room agree.
    var appearanceName: NSAppearance.Name? {
        switch self {
        case .midnight, .phosphor: return .darkAqua
        case .parchment: return .aqua
        case .system: return nil
        }
    }

    func resolvedName(macIsDark: Bool) -> NSAppearance.Name {
        appearanceName ?? (macIsDark ? .darkAqua : .aqua)
    }

    /// The Mac's appearance, not NSApp's. The app sets NSApp, so reading it back would echo the choice.
    /// AppleInterfaceStyle lives in the global domain; the argument domain wins when a test sets it,
    /// and that domain is never written to disk.
    ///
    /// Beta 16: a diagnostic run (a fresh, disposable library) keeps Silkwire's preferences in
    /// memory (`IsolatedDefaults`), which never sees the global domain. Match my Mac read "light"
    /// there on a dark Mac and opened in Parchment. When Silkwire's own store has no answer, the
    /// Mac's own setting decides. Test builds never read the real Mac: a test stands in for it in
    /// the argument domain, or in Silkwire's own store as before.
    static var macIsDark: Bool {
        if let style = SilkwireDefaults.store.string(forKey: "AppleInterfaceStyle") { return style == "Dark" }
        return macStyle() == "Dark"
    }
    private static func macStyle() -> String? {
        #if SILKWIRE_TEST_HARNESS
        return UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["AppleInterfaceStyle"] as? String
        #else
        return UserDefaults.standard.string(forKey: "AppleInterfaceStyle")
        #endif
    }

    @MainActor func applyToApplication() {
        AppearanceFollow.shared.noteSavedRaw(rawValue)
    }
}

/// The one appearance for every window. Title bar, toolbar, sidebar, room, sheets and Settings
/// all read this. A fixed theme ignores the Mac. Nothing saved, or a saved
/// Match my Mac, follows the Mac and updates while the app is open.
@Observable final class AppearanceFollow {
    static let shared = AppearanceFollow()
    private(set) var choice: ThemeChoice
    private(set) var macIsDark: Bool
    @ObservationIgnored private var watchers: [NSObjectProtocol] = []

    var darkChoice: ThemeChoice { choice.appearanceName == .darkAqua ? choice : .midnight }
    var darkPalette: ThemePalette { darkChoice.palette(systemIsDark: true) }
    var terminalPrompt: String? { darkPalette.dark.terminalPrompt }

    var scheme: ColorScheme { choice.palette(systemIsDark: macIsDark).colorScheme }
    var nsAppearance: NSAppearance { NSAppearance(named: choice.resolvedName(macIsDark: macIsDark)) ?? NSAppearance(named: .aqua)! }

    private init() {
        choice = ThemeChoice.decode(SilkwireDefaults.store.string(forKey: ThemeChoice.storageKey))
        macIsDark = ThemeChoice.macIsDark
    }
}

@MainActor extension AppearanceFollow {
    /// Reads the saved choice and paints every window. Does not write the choice.
    func applySaved() {
        let next = ThemeChoice.decode(SilkwireDefaults.store.string(forKey: ThemeChoice.storageKey))
        if choice != next { choice = next }
        let dark = ThemeChoice.macIsDark
        if macIsDark != dark { macIsDark = dark }
        installWatchers()
        push()
    }

    /// The picker wrote a raw value. Empty still means nothing saved.
    func noteSavedRaw(_ raw: String) {
        let next = ThemeChoice.decode(raw)
        if choice != next { choice = next }
        push()
    }

    /// The Mac's light or dark setting changed. A fixed theme stays put.
    func macChanged() {
        let dark = ThemeChoice.macIsDark
        guard dark != macIsDark else { return }
        macIsDark = dark
        guard choice == .system else { return }
        push()
    }

    func paint(_ window: NSWindow) {
        let appearance = nsAppearance
        if window.appearance?.name != appearance.name { window.appearance = appearance }
    }

    private func push() {
        let appearance = nsAppearance
        if NSApp.appearance?.name != appearance.name { NSApp.appearance = appearance }
        for window in NSApp.windows { paint(window) }
    }

    private func installWatchers() {
        guard watchers.isEmpty else { return }
        let mac = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppearanceFollow.shared.macChanged() }
        }
        // Synchronous on the posting thread, before the sheet is shown. The room, Settings
        // and setup paint themselves in viewDidMoveToWindow, which is earlier than this.
        let sheet = NotificationCenter.default.addObserver(
            forName: NSWindow.willBeginSheetNotification, object: nil, queue: nil) { note in
            guard Thread.isMainThread, let parent = note.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                AppearanceFollow.shared.paint(parent)
                if let sheet = parent.attachedSheet { AppearanceFollow.shared.paint(sheet) }
            }
        }
        watchers = [mac, sheet]
    }
}

// Applies the saved theme to the whole app (every window and sheet) and keeps it current.
struct SilkwireAppearance: ViewModifier {
    @AppStorage(ThemeChoice.storageKey, store: SilkwireDefaults.store) private var themeRaw = ThemeChoice.unsavedRaw
    private let follow = AppearanceFollow.shared
    func body(content: Content) -> some View {
        content
            .background(AppearanceAnchor())
            .onAppear { follow.applySaved() }
            .onChange(of: themeRaw) { _, raw in follow.noteSavedRaw(raw) }
    }
}

/// Paints the window this view is in with the one appearance, as soon as the view has a window,
/// which is before the first frame. Sheets and Settings use this; the room's WindowChrome does too.
struct AppearanceAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Anchor() }
    func updateNSView(_ view: NSView, context: Context) { (view as? Anchor)?.paint() }
    final class Anchor: NSView {
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); paint() }
        func paint() { if let window { AppearanceFollow.shared.paint(window) } }
    }
}

extension View {
    func silkwireAppearance() -> some View { modifier(SilkwireAppearance()) }
}

// A whisper-quiet paper grain, shown only in Parchment. It never takes clicks and is
// invisible to VoiceOver. The pattern is fixed, so it never shimmers while you work.
struct PaperGrain: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        if scheme == .light {
            Canvas(rendersAsynchronously: true) { context, size in
                let cell: CGFloat = 4
                let columns = Int(size.width / cell) + 1, rows = Int(size.height / cell) + 1
                let ink = ThemePalette.parchment.ink.color
                for row in 0..<rows {
                    for column in 0..<columns {
                        let value = PaperGrain.noise(column, row)
                        guard value > 0.86 else { continue }
                        let rect = CGRect(x: CGFloat(column) * cell, y: CGFloat(row) * cell, width: 1, height: 1)
                        context.fill(Path(rect), with: .color(ink.opacity((value - 0.86) * 0.35)))
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    // Deterministic 0...1 value per grain cell.
    static func noise(_ x: Int, _ y: Int) -> Double {
        var h = UInt64(truncatingIfNeeded: x &* 374_761_393 &+ y &* 668_265_263)
        h = (h ^ (h >> 13)) &* 1_274_126_177
        h ^= h >> 16
        return Double(h & 0xFFFF) / 65_535
    }
}

// Parchment polish: a near-white conversation canvas so bubbles stand off the page,
// a solid brand mark (black on Parchment, white on Midnight) and a theme-aware Send.
extension ThemePalette {
    /// Style guide (Nov 2): the conversation area is the board surface in both themes (Parchment was near-white).
    var canvas: ThemeRGB { surface }
    /// Near-white paper for teammate cards, fields and the reading page on Parchment.
    var paperWhite: ThemeRGB { ThemeRGB(red: 0.992, green: 0.984, blue: 0.969) }
    var brandMark: ThemeRGB { isLight ? ThemeRGB(red: 0, green: 0, blue: 0) : ThemeRGB(red: 1, green: 1, blue: 1) }
    var sendFill: ThemeRGB { isLight ? ThemeRGB(red: 0.42, green: 0.212, blue: 0.075) : dark.sendFill }
}

// Reading comfort: Midnight gets lighter charcoal bubbles and soft off-white body text
// (bright white on near-black is harsh for long reading); Parchment keeps deep ink.
// Staging's orange marker deepens to burnt orange on Parchment so it stays readable.
extension ThemePalette {
    /// On paper, teammate cards are brighter than the user’s own messages.
    var agentBubble: ThemeRGB { isLight ? paperWhite : jasonBubble }
    /// Confirmed success only (a real passing receipt, "Ready").
    /// Parchment green is a shade deeper than the guide (#2E7D4F) so 12 pt pill text clears 4.5:1 on its tint.
    var success: ThemeRGB { isLight ? ThemeRGB(red: 0.13, green: 0.40, blue: 0.24) : ThemeRGB(red: 0.37, green: 0.83, blue: 0.54) }
    /// Jason must act, or something needs attention. Always paired with an icon, never color alone.
    /// Parchment burnt orange is a shade deeper than the guide (#985218) so pill text clears 4.5:1 on the page too.
    var attention: ThemeRGB { isLight ? ThemeRGB(red: 0.52, green: 0.27, blue: 0.07) : ThemeRGB(red: 0.96, green: 0.70, blue: 0.26) }
    /// Alexandria's page: Parchment keeps its bright sheet; Midnight reads on its nearest-black pane.
    var reading: ThemeRGB { isLight ? paperWhite : dark.reading }
    var bodyInk: ThemeRGB { isLight ? ink : dark.readingInk }
    /// Beta 16 polish: the person's own messages read with more contrast than teammates' text,
    /// in every theme (Parchment: a step darker than its deep ink, on the user's own sheet).
    var userInk: ThemeRGB { isLight ? ThemeRGB(hex: 0x0a0704) : dark.userInk }
    var stagingTint: ThemeRGB { isLight ? ThemeRGB(red: 0.62, green: 0.27, blue: 0) : ThemeRGB(red: 1, green: 0.584, blue: 0) }
}

extension ThemeRGB {
    /// A 0xRRGGBB value, as written in Jason's style guides.
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255)
    }
}

// Shared dark surface roles for chat, Alexandria and Future.
extension ThemePalette {
    /// Card, column and field edges on dark surfaces.
    var border: ThemeRGB { dark.line }
    /// The selected conversation in the sidebar.
    var selectedRow: ThemeRGB { dark.selected }
    /// Solid chip backgrounds behind each teammate's initial; nil uses a tint of their color.
    func chipFill(_ name: String) -> ThemeRGB? {
        guard !isLight else { return nil }
        if let amount = dark.chipTint { return card.mixed(with: identity(name), amount: amount) }
        switch Self.seatKey(name) {
        case "eve": return ThemeRGB(hex: 0x292541)
        case "claude": return ThemeRGB(hex: 0x362b21)
        case "codex": return ThemeRGB(hex: 0x203330)
        case "grok": return ThemeRGB(hex: 0x1f2942)
        default: return nil
        }
    }
}
