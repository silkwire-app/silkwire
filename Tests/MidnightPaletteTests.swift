import AppKit
import Foundation
import SwiftUI

// Midnight blue (Jason, Nov 29): one Midnight palette, sampled from Claude.app's reference
// screenshots, read by every Midnight surface. Expected values are literals (never the app's
// own constants), so a wrong value can't pass by agreeing with itself.
//   1. The palette, role by role.
//   2. Settings, Workbench, onboarding, logo tiles and the room chrome resolve to it in Midnight.
//   3. Parchment and Light resolve exactly as at 237403a.
//   4. Contrast guard: muted labels, selected rows and focus rings are at least as readable as
//      at 237403a; all text clears WCAG AA; status colors stay readable on every new surface.
@main struct MidnightPaletteTests {
    @MainActor static func main() {
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func rgb(_ hex: UInt32) -> ThemeRGB { ThemeRGB(hex: hex) }
        func hexString(_ c: ThemeRGB) -> String { String(format: "#%02x%02x%02x", Int((c.red * 255).rounded()), Int((c.green * 255).rounded()), Int((c.blue * 255).rounded())) }
        func contrast(_ a: ThemeRGB, _ b: ThemeRGB) -> Double { ThemeRGB.contrast(a, b) }

        // MARK: 1. The palette
        let M = ThemePalette.Midnight.self
        let expected: [(String, ThemeRGB, UInt32)] = [
            ("frame", M.frame, 0x121019), ("sidebar", M.sidebar, 0x131119), ("base", M.base, 0x0f0e15), ("reading", M.reading, 0x141219),
            ("panel", M.panel, 0x191722), ("raised", M.raised, 0x1d1a27), ("card", M.card, 0x211e2c), ("accentCard", M.accentCard, 0x241f37),
            ("hover", M.hover, 0x262233), ("field", M.field, 0x0c0b11), ("line", M.line, 0x2c2938), ("lineStrong", M.lineStrong, 0x3b3749),
            ("fieldEdge", M.fieldEdge, 0x4b4753), ("selected", M.selected, 0x241d39), ("selectedEdge", M.selectedEdge, 0x8d77d9),
            ("ink", M.ink, 0xecebf1), ("readingInk", M.readingInk, 0xe3e1ea), ("ink2", M.ink2, 0xbdbccb), ("muted", M.muted, 0xaeadbb),
            ("link", M.link, 0xb9a7ff), ("accent", M.accent, 0xb696fc)
        ]
        for (name, value, hex) in expected { check(value == rgb(hex), "palette \(name) is \(String(format: "#%06x", hex)) (is \(hexString(value)))") }
        check(M.roles.count == expected.count && zip(M.roles, expected).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }, "the role table lists every role once, in order")
        for (name, value) in M.roles where !["ink", "readingInk", "ink2", "muted", "link", "accent", "selectedEdge", "fieldEdge", "lineStrong", "line"].contains(name) {
            check(value.relativeLuminance < 0.02 && value.blue > value.red && value.red >= value.green, "\(name) is blue-black: dark, with blue above red above green (\(hexString(value)))")
        }
        // Layering like the references: reading pane nearest black, panels around it bluer and lighter.
        check(M.field.relativeLuminance < M.base.relativeLuminance && M.base.relativeLuminance < M.reading.relativeLuminance, "wells sit below the base, the base below the reading page")
        check(M.reading.relativeLuminance < M.panel.relativeLuminance && M.panel.relativeLuminance < M.raised.relativeLuminance && M.raised.relativeLuminance < M.card.relativeLuminance, "reading page < panels < raised rows < cards")
        check(M.panel.blue - M.panel.red > M.reading.blue - M.reading.red, "the panels around the reading page are bluer than it")

        // MARK: 2. Every Midnight table resolves to the palette
        func resolved(_ color: NSColor, _ name: NSAppearance.Name) -> (ThemeRGB, Double) {
            var out = (ThemeRGB(red: 0, green: 0, blue: 0), 0.0)
            NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
                let c = color.usingColorSpace(.sRGB)!
                out = (ThemeRGB(red: Double(c.redComponent), green: Double(c.greenComponent), blue: Double(c.blueComponent)), Double(c.alphaComponent))
            }
            return out
        }
        func resolved(_ color: Color, _ name: NSAppearance.Name) -> (ThemeRGB, Double) { resolved(NSColor(color), name) }
        func same(_ a: (ThemeRGB, Double), _ b: ThemeRGB, alpha: Double = 1) -> Bool {
            abs(a.0.red - b.red) < 0.002 && abs(a.0.green - b.green) < 0.002 && abs(a.0.blue - b.blue) < 0.002 && abs(a.1 - alpha) < 0.002
        }
        let dark = NSAppearance.Name.darkAqua, light = NSAppearance.Name.aqua
        let midnightTables: [(String, Color, UInt32)] = [
            ("Settings page", SettingsInk.page, 0x0f0e15), ("Settings sidebar", SettingsInk.side, 0x131119), ("Settings card", SettingsInk.card, 0x191722),
            ("Settings raised control", SettingsInk.cardRaised, 0x211e2c), ("Settings line", SettingsInk.line, 0x2c2938), ("Settings strong line", SettingsInk.line2, 0x3b3749),
            ("Settings field", SettingsInk.field, 0x0c0b11), ("Settings secondary text", SettingsInk.ink2, 0xbdbccb), ("Settings muted text", SettingsInk.ink3, 0xaeadbb),
            ("Settings off marker", SettingsInk.off, 0xaeadbb), ("Settings selected row", SettingsInk.selected, 0x241d39), ("Settings selected edge", SettingsInk.selectedEdge, 0x8d77d9),
            ("Settings link", SettingsInk.link, 0xb9a7ff),
            ("Workbench surface", WB.surf, 0x191722), ("Workbench surface 2", WB.surf2, 0x211e2c), ("Workbench raised", WB.raise, 0x1d1a27), ("Workbench hover", WB.hover, 0x262233),
            ("Workbench field", WB.field, 0x0c0b11), ("Workbench line", WB.line, 0x2c2938), ("Workbench strong line", WB.line2, 0x3b3749), ("Workbench text", WB.ink, 0xecebf1),
            ("Workbench secondary text", WB.ink2, 0xbdbccb), ("Workbench muted text", WB.ink3, 0xaeadbb), ("Workbench link", WB.acc, 0xb9a7ff),
            ("Setup window", SetupColors.window, 0x191722), ("Setup side panel", SetupColors.panel, 0x131119), ("Setup card", SetupColors.card, 0x211e2c),
            ("Setup card hover", SetupColors.cardHover, 0x262233), ("Setup disabled fill", SetupColors.disabledFill, 0x3b3749), ("Setup badge", SetupColors.badgeGrey, 0x2c2938),
            ("Setup selected card", SetupColors.cardSelected, 0x241d39), ("Setup line", SetupColors.line, 0x2c2938), ("Setup strong line", SetupColors.line2, 0x3b3749),
            ("Setup text", SetupColors.text, 0xecebf1), ("Setup secondary text", SetupColors.text2, 0xbdbccb), ("Setup muted text", SetupColors.text3, 0xaeadbb),
            ("room sidebar", SilkwireTheme.sidebar, 0x131119), ("room base (canvas)", SilkwireTheme.canvas, 0x0f0e15), ("room column", SilkwireTheme.columnFill, 0x191722),
            ("open-project panel", SilkwireTheme.panel, 0x131119), ("selected room", SilkwireTheme.selectedRow, 0x241d39), ("selected room edge", SilkwireTheme.selectedEdge, 0x8d77d9),
            ("composer and search fields", SilkwireTheme.fieldFill(0.035), 0x0c0b11), ("Alexandria and Future rows", SilkwireTheme.tile(0.035), 0x1d1a27),
            ("North Stars card", SilkwireTheme.northStarsFill, 0x241f37), ("Future drawer", SilkwireTheme.futureDrawer, 0x191722), ("Alexandria page", SilkwireTheme.reading, 0x141219), ("message cards", SilkwireTheme.agentBubble, 0x211e2c),
            ("your messages", SilkwireTheme.jasonBubble, 0x211e2c), ("hairlines", SilkwireTheme.line, 0x2c2938), ("muted text", SilkwireTheme.inkSoft, 0xaeadbb),
            ("reading text", SilkwireTheme.bodyInk, 0xe3e1ea), ("accent", SilkwireTheme.accent, 0xb696fc)
        ]
        for (name, color, hex) in midnightTables { check(same(resolved(color, dark), rgb(hex)), "Midnight \(name) is \(String(format: "#%06x", hex)) (is \(hexString(resolved(color, dark).0)))") }
        check(same(resolved(SilkwireTheme.windowNSColor, dark), rgb(0x121019)), "Midnight window frame is #121019")
        check(same(resolved(SettingsInk.windowNSColor, dark), rgb(0x0f0e15)), "Midnight Settings window is the base #0f0e15 (no system charcoal behind any page)")
        check(TeammateLogo.midnightTile == 0x211e2c && rgb(TeammateLogo.midnightTile) == M.card, "Midnight logo tiles are the palette's card")

        // MARK: 3. Parchment and Light: exactly as at 237403a
        let lightTables: [(String, Color, UInt32)] = [
            ("Settings ok", SettingsInk.ok, 0x1b6e3e), ("Settings warn", SettingsInk.warn, 0x8a5300), ("Settings error", SettingsInk.error, 0xad241b), ("Settings off", SettingsInk.off, 0x635a51),
            ("Settings busy", SettingsInk.busy, 0x2c58a8), ("Settings primary", SettingsInk.primaryFill, 0x8a4416), ("Settings link", SettingsInk.link, 0x8a4416), ("Settings card", SettingsInk.card, 0xfcf9f3),
            ("Settings raised", SettingsInk.cardRaised, 0xf1eadd), ("Settings line", SettingsInk.line, 0xddd2bf), ("Settings line2", SettingsInk.line2, 0xc9bba3), ("Settings field", SettingsInk.field, 0xffffff),
            ("Settings page", SettingsInk.page, 0xf5f0e6), ("Settings side", SettingsInk.side, 0xede6d9), ("Settings ink2", SettingsInk.ink2, 0x4c443d), ("Settings ink3", SettingsInk.ink3, 0x635a51),
            ("Settings selected", SettingsInk.selected, 0xeadccd), ("Settings selected edge", SettingsInk.selectedEdge, 0xb98a63),
            ("Workbench surf", WB.surf, 0xfcf9f3), ("Workbench surf2", WB.surf2, 0xf1eadd), ("Workbench raise", WB.raise, 0xfffdf9), ("Workbench hover", WB.hover, 0xe9e0cf), ("Workbench field", WB.field, 0xffffff),
            ("Workbench line", WB.line, 0xddd2bf), ("Workbench line2", WB.line2, 0xc9bba3), ("Workbench ink", WB.ink, 0x221d18), ("Workbench ink2", WB.ink2, 0x4c443d), ("Workbench ink3", WB.ink3, 0x635a51),
            ("Workbench acc", WB.acc, 0x8a4416), ("Workbench accFill", WB.accFill, 0x8a4416), ("Workbench ok", WB.ok, 0x1b6e3e), ("Workbench warn", WB.warn, 0x8a5300), ("Workbench focus", WB.focus, 0x2c58a8),
            ("Setup window", SetupColors.window, 0xFAFAFA), ("Setup panel", SetupColors.panel, 0xF1F0F4), ("Setup card", SetupColors.card, 0xFFFFFF), ("Setup card hover", SetupColors.cardHover, 0xF4F3F7),
            ("Setup disabled", SetupColors.disabledFill, 0xE4E2EA), ("Setup badge", SetupColors.badgeGrey, 0xEFEEF3), ("Setup selected", SetupColors.cardSelected, 0xF4F1FE), ("Setup line", SetupColors.line, 0xE6E5EA),
            ("Setup line2", SetupColors.line2, 0xCFCED6), ("Setup text", SetupColors.text, 0x1B1B1F), ("Setup text2", SetupColors.text2, 0x52525B), ("Setup text3", SetupColors.text3, 0x6B6B75),
            ("Setup accent", SetupColors.accent, 0x6447DB), ("Setup warn", SetupColors.warn, 0x9A5600)
        ]
        for (name, color, hex) in lightTables { check(same(resolved(color, light), rgb(hex)), "Light/Parchment \(name) unchanged at \(String(format: "#%06x", hex))") }
        // Midnight's status and accent-family values that were not part of this change stay put too.
        for (name, color, hex) in [("Settings ok", SettingsInk.ok, 0x5fd393), ("Settings warn", SettingsInk.warn, 0xf2b25c), ("Settings error", SettingsInk.error, 0xff8f86),
                                   ("Settings primary", SettingsInk.primaryFill, 0x6f4fe6), ("Workbench focus", WB.focus, 0xd2c6ff), ("Setup accent", SetupColors.accent, 0xA891FA)] as [(String, Color, UInt32)] {
            check(same(resolved(color, dark), rgb(hex)), "Midnight \(name) keeps \(String(format: "#%06x", hex))")
        }
        let paper = ThemePalette.parchment
        check(paper == ThemePalette(name: "Parchment", isLight: true, accent: ThemeRGB(red: 0.565, green: 0.282, blue: 0.102), sidebar: ThemeRGB(red: 0.918, green: 0.875, blue: 0.784),
                                    sidebarFloor: ThemeRGB(red: 0.906, green: 0.863, blue: 0.769), surface: ThemeRGB(red: 0.937, green: 0.902, blue: 0.824), card: ThemeRGB(red: 0.973, green: 0.949, blue: 0.894),
                                    window: ThemeRGB(red: 0.937, green: 0.902, blue: 0.824), ink: ThemeRGB(red: 0.169, green: 0.129, blue: 0.094), secondaryInk: ThemeRGB(red: 0.420, green: 0.353, blue: 0.278),
                                    lineOpacity: 0.22, washStrength: 1.6, well: ThemeRGB(red: 0.169, green: 0.129, blue: 0.094), wellStrength: 0.3, jasonBubble: ThemeRGB(red: 0.914, green: 0.902, blue: 0.871),
                                    identities: ["user": ThemeRGB(red: 0.243, green: 0.290, blue: 0.369), "eve": ThemeRGB(red: 0.416, green: 0.247, blue: 0.710), "claude": ThemeRGB(red: 0.600, green: 0.255, blue: 0.098),
                                                 "codex": ThemeRGB(red: 0.110, green: 0.400, blue: 0.373), "grok": ThemeRGB(red: 0.173, green: 0.369, blue: 0.620)],
                                    projectBlue: ThemeRGB(red: 0.173, green: 0.369, blue: 0.620)), "Parchment's palette is exactly 237403a's")
        check(paper.agentBubble == paper.paperWhite && paper.reading == paper.paperWhite && paper.bodyInk == paper.ink && paper.border == rgb(0x2c2938) && paper.selectedRow == rgb(0x241d39),
              "Parchment's derived colors are unchanged (border and selectedRow are Midnight-only, as at 237403a)")
        // Parchment adaptive colors that changed for Midnight resolve exactly as before in light windows.
        check(same(resolved(SilkwireTheme.panel, light), paper.ink, alpha: 0.018 * 1.6), "Parchment open-project panel: the same faint wash")
        check(same(resolved(SilkwireTheme.tile(0.035), light), paper.ink, alpha: 0.035 * 1.6), "Parchment Alexandria/Future rows: the same faint wash")
        check(same(resolved(SilkwireTheme.northStarsFill, light), paper.accent, alpha: 0.07), "Parchment North Stars: the same accent tint")
        check(same(resolved(SilkwireTheme.fieldFill(0.035), light), paper.ink, alpha: 0.035 * 1.6) && same(resolved(SilkwireTheme.wash(0.035), light), paper.ink, alpha: 0.035 * 1.6),
              "Parchment composer and search fields: the same wash as before")
        check(resolved(SilkwireTheme.columnFill, light).1 == 0 && resolved(SilkwireTheme.selectedEdge, light).1 == 0, "Parchment draws no column fill and no selected-room edge (as before)")
        check(same(resolved(SilkwireTheme.windowNSColor, light), paper.window), "Parchment window frame unchanged")
        check(same(resolved(SilkwireTheme.futureDrawer, light), paper.paperWhite) && same(resolved(SilkwireTheme.reading, light), paper.paperWhite), "Parchment Future and Alexandria drawers keep their bright sheet")
        var systemLight = (ThemeRGB(red: 0, green: 0, blue: 0), 0.0)
        systemLight = resolved(NSColor.windowBackgroundColor, light)
        check(same(resolved(SettingsInk.windowNSColor, light), systemLight.0, alpha: systemLight.1), "Light/Parchment Settings window keeps the system's own color")

        // MARK: 4. Contrast guard (237403a's values as literals)
        struct Pair { let what: String; let old: Double; let new: Double }
        var pairs: [Pair] = []
        func guardPair(_ what: String, oldFG: UInt32, oldBG: UInt32, newFG: ThemeRGB, newBG: ThemeRGB) {
            let pair = Pair(what: what, old: contrast(rgb(oldFG), rgb(oldBG)), new: contrast(newFG, newBG)); pairs.append(pair)
            check(pair.new >= pair.old - 0.005 && pair.new >= 4.5, String(format: "%@: %.2f:1, was %.2f:1", what, pair.new, pair.old))
        }
        // Muted labels: room (old #a8a8a8), Settings and Workbench (old #9d9cad), setup (old #8e8e98).
        guardPair("muted label on the sidebar", oldFG: 0xa8a8a8, oldBG: 0x0d0d10, newFG: M.muted, newBG: M.sidebar)
        guardPair("muted label on a room column", oldFG: 0xa8a8a8, oldBG: 0x151519, newFG: M.muted, newBG: M.panel)
        guardPair("muted label on the base", oldFG: 0xa8a8a8, oldBG: 0x151519, newFG: M.muted, newBG: M.base)
        guardPair("muted label on a message card", oldFG: 0xa8a8a8, oldBG: 0x1c1c21, newFG: M.muted, newBG: M.card)
        guardPair("muted label on a raised row", oldFG: 0xa8a8a8, oldBG: 0x1c1c21, newFG: M.muted, newBG: M.raised)
        guardPair("muted label on the North Stars card", oldFG: 0xa8a8a8, oldBG: 0x1c1c21, newFG: M.muted, newBG: M.accentCard)
        guardPair("muted label on the reading page", oldFG: 0xa8a8a8, oldBG: 0x151519, newFG: M.muted, newBG: M.reading)
        guardPair("muted label on the selected room", oldFG: 0xa8a8a8, oldBG: 0x212127, newFG: M.muted, newBG: M.selected)
        guardPair("Settings muted label on its sidebar", oldFG: 0x9d9cad, oldBG: 0x131119, newFG: M.muted, newBG: M.sidebar)
        guardPair("Settings muted label on its page", oldFG: 0x9d9cad, oldBG: 0x0f0e15, newFG: M.muted, newBG: M.base)
        guardPair("Settings muted label on a card", oldFG: 0x9d9cad, oldBG: 0x18171f, newFG: M.muted, newBG: M.panel)
        guardPair("Settings muted label on a raised control", oldFG: 0x9d9cad, oldBG: 0x201e29, newFG: M.muted, newBG: M.card)
        guardPair("Settings muted label on the selected row", oldFG: 0x9d9cad, oldBG: 0x2a2440, newFG: M.muted, newBG: M.selected)
        guardPair("Workbench muted label on its surface", oldFG: 0x9d9cad, oldBG: 0x191722, newFG: M.muted, newBG: M.panel)
        guardPair("Workbench muted label on hover", oldFG: 0x9d9cad, oldBG: 0x262233, newFG: M.muted, newBG: M.hover)
        guardPair("setup muted label on its window", oldFG: 0x8e8e98, oldBG: 0x1c1c1f, newFG: M.muted, newBG: M.panel)
        guardPair("setup muted label on a card", oldFG: 0x8e8e98, oldBG: 0x242428, newFG: M.muted, newBG: M.card)
        guardPair("setup muted label on a hovered card", oldFG: 0x8e8e98, oldBG: 0x2c2c31, newFG: M.muted, newBG: M.hover)
        guardPair("setup secondary text on a card", oldFG: 0xb4b4bc, oldBG: 0x242428, newFG: M.ink2, newBG: M.card)
        // Selected rows: the title on the fill, and (non-text) the row against what's around it.
        guardPair("selected room title (white)", oldFG: 0xffffff, oldBG: 0x212127, newFG: ThemeRGB(red: 1, green: 1, blue: 1), newBG: M.selected)
        guardPair("selected Settings row title", oldFG: 0xecebf1, oldBG: 0x2a2440, newFG: M.ink, newBG: M.selected)
        guardPair("selected setup card text", oldFG: 0xF4F4F6, oldBG: 0x2A2638, newFG: M.ink, newBG: M.selected)
        let oldRoomSelection = max(contrast(rgb(0x212127), rgb(0x0d0d10)), 0)
        check(contrast(M.selectedEdge, M.sidebar) >= 3 && contrast(M.selectedEdge, M.sidebar) > oldRoomSelection,
              String(format: "the selected room's new edge stands out %.2f:1 from the sidebar (the old fill alone: %.2f:1)", contrast(M.selectedEdge, M.sidebar), oldRoomSelection))
        check(contrast(M.selectedEdge, M.sidebar) >= contrast(rgb(0x8d77d9), rgb(0x131119)) - 0.005, "the selected Settings row keeps its edge contrast")
        // Focus rings and accent text: drawn in the accent (and Workbench's focus color).
        guardPair("focus ring / accent on a room column", oldFG: 0xb391fc, oldBG: 0x151519, newFG: M.accent, newBG: M.panel)
        guardPair("focus ring / accent on the base", oldFG: 0xb391fc, oldBG: 0x151519, newFG: M.accent, newBG: M.base)
        guardPair("focus ring / accent on the sidebar", oldFG: 0xb391fc, oldBG: 0x0d0d10, newFG: M.accent, newBG: M.sidebar)
        guardPair("focus ring / accent on a message card", oldFG: 0xb391fc, oldBG: 0x1c1c21, newFG: M.accent, newBG: M.card)
        guardPair("accent on the selected room", oldFG: 0xb391fc, oldBG: 0x212127, newFG: M.accent, newBG: M.selected)
        guardPair("focus ring / accent in a field", oldFG: 0xb391fc, oldBG: 0x151519, newFG: M.accent, newBG: M.field)
        guardPair("Workbench focus ring on its surface", oldFG: 0xd2c6ff, oldBG: 0x191722, newFG: rgb(0xd2c6ff), newBG: M.panel)
        guardPair("Settings link on its card", oldFG: 0xb9a6ff, oldBG: 0x18171f, newFG: M.link, newBG: M.panel)
        // Body text.
        guardPair("reading text on the Alexandria page", oldFG: 0xdbdbe0, oldBG: 0x151519, newFG: M.readingInk, newBG: M.reading)
        guardPair("reading text on a message card", oldFG: 0xdbdbe0, oldBG: 0x1c1c21, newFG: M.readingInk, newBG: M.card)

        // Status colors keep their meaning: every one clears 4.5:1 on every new surface it can sit on.
        let surfaces: [(String, ThemeRGB)] = [("base", M.base), ("sidebar", M.sidebar), ("reading", M.reading), ("panel", M.panel), ("raised", M.raised), ("card", M.card), ("hover", M.hover), ("field", M.field)]
        let statuses: [(String, UInt32)] = [("success", 0x5ed48a), ("attention", 0xf5b342), ("Settings ok", 0x5fd393), ("Settings warn", 0xf2b25c), ("Settings error / danger", 0xff8f86),
                                            ("Settings busy", 0x93b3ff), ("Staging orange", 0xff9500), ("setup success", 0x5BD08A), ("setup warn", 0xF2B65A)]
        let night = ThemePalette.midnight
        check(night.success == ThemeRGB(red: 0.37, green: 0.83, blue: 0.54) && night.attention == ThemeRGB(red: 0.96, green: 0.70, blue: 0.26) && night.stagingTint == ThemeRGB(red: 1, green: 0.584, blue: 0),
              "Midnight status colors are unchanged values")
        for (status, hex) in statuses {
            let worst = surfaces.map { ($0.0, contrast(rgb(hex), $0.1)) }.min { $0.1 < $1.1 }!
            check(worst.1 >= 4.5, String(format: "%@ is readable on every Midnight surface (lowest %.2f:1, on %@)", status, worst.1, worst.0))
        }
        // The close-column button is a filled light-red circle with a white × (no text): the non-text bar
        // is 3:1 against the column header and base it sits on. Its white × is unchanged.
        let closeRed = ThemeRGB(red: 0.87, green: 0.36, blue: 0.36)
        check(contrast(closeRed, M.panel) >= 3 && contrast(closeRed, M.base) >= 3 && contrast(closeRed, M.panel) >= contrast(closeRed, rgb(0x151519)) - 0.2,
              String(format: "the destructive close button stays clear (%.2f:1 on a column, %.2f:1 on the base; was %.2f:1)", contrast(closeRed, M.panel), contrast(closeRed, M.base), contrast(closeRed, rgb(0x151519))))
        for name in ["Jason", "Eve", "Claude", "Codex", "Grok"] {
            check(contrast(night.identity(name), M.card) >= 4.5 && contrast(night.identity(name), M.panel) >= 4.5, "\(name)'s name color is readable on cards and columns")
        }

        print("\nContrast guard (237403a → now):")
        for pair in pairs { print(String(format: "  %-44@ %5.2f → %5.2f", pair.what as NSString, pair.old, pair.new)) }
        print("MidnightPaletteTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
