import AppKit
import Foundation
import SwiftUI
import Vision

// Upgrade from a 9b9888f test profile (Tests/Fixtures/SettingsUpgrade-9b9888f, written by
// 9b9888f's own store and Team panel). Its rooms already hold Team panel preview picks.
// After the upgrade those picks are still visible, but opening the new Settings (every section,
// every teammate) and the Team panel must not turn them into active overrides or copy them
// into app defaults, in memory or on disk. Both library formats: SQLite (installed Staging)
// and workspace.json. Synthetic data only; nothing connects and no provider is contacted.
/// A window origin well outside every display (the union of all screens), so a test window
/// never appears on Jason's desktop whatever his display layout.
@MainActor fileprivate func offscreenRect(width: CGFloat, height: CGFloat) -> NSRect {
    let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    let union = screens.isNull ? NSRect(x: 0, y: 0, width: 10000, height: 10000) : screens
    return NSRect(x: union.minX - 14000, y: union.minY - 14000, width: width, height: height)
}

@main struct SettingsUpgradeTests {
    static let alpha = "Alpha", bravo = "Bravo", charlie = "Charlie"
    static let alphaClaude = RoomTeammateSetting(model: "fixture-opus", effort: "high", speed: nil)
    static let alphaCodex = RoomTeammateSetting(model: "fixture-sol", effort: "medium", speed: nil)
    static let bravoClaude = RoomTeammateSetting(model: nil, effort: nil, speed: "fast")

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        func spin(_ n: Int = 2) { for _ in 0..<n { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) } }
        let fixture = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Tests/Fixtures/SettingsUpgrade-9b9888f")
        check(FileManager.default.fileExists(atPath: fixture.appendingPathComponent("json/workspace.json").path)
              && FileManager.default.fileExists(atPath: fixture.appendingPathComponent("sqlite/SQLite Library/Library.sqlite").path), "the 9b9888f test profile is present")

        /// What a person can read: the view drawn to pixels, then read back with on-device OCR
        /// (Vision). Normalized to lowercase letters and digits so "·" or line breaks don't matter.
        func visible(_ view: NSView) -> String {
            view.layoutSubtreeIfNeeded(); view.display()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "" }
            view.cacheDisplay(in: view.bounds, to: rep)
            // Popovers draw no background of their own: lay the window's background under the
            // drawing, as on screen, so OCR doesn't read dark text on transparent (black) pixels.
            guard let drawn = rep.cgImage, let context = CGContext(data: nil, width: drawn.width, height: drawn.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return "" }
            var background = NSColor.windowBackgroundColor.cgColor
            view.effectiveAppearance.performAsCurrentDrawingAppearance { background = NSColor.windowBackgroundColor.cgColor }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            context.draw(drawn, in: CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            guard let image = context.makeImage() else { return "" }
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
            return String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        }
        func has(_ text: String, _ phrase: String) -> Bool { text.contains(String(phrase.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })) }

        for format in ["sqlite", "json"] {
            let root = try NativeTemporaryDirectory.createWorkspace()
            defer { try? FileManager.default.removeItem(at: root) }
            let source = fixture.appendingPathComponent(format)
            for item in try FileManager.default.contentsOfDirectory(atPath: source.path) {
                try FileManager.default.copyItem(at: source.appendingPathComponent(item), to: root.appendingPathComponent(item))
            }
            var store: ConversationStore! = ConversationStore(directory: root, sqlite: format == "sqlite")
            check(store.storageError == nil, "\(format): the 9b9888f profile opens")
            func room(_ title: String) -> UUID { store.conversations.first { $0.title == title }?.id ?? UUID() }
            let a = room(alpha), b = room(bravo), c = room(charlie)
            check(store.conversation.id == a && store.conversations.count == 3, "\(format): Alpha is open and all three rooms are there")

            // Before opening anything: the picks are visible as earlier preview picks, not overrides.
            func untouched(_ moment: String) {
                check(store.legacyPreviewPick("claude", in: a) == alphaClaude && store.legacyPreviewPick("codex", in: a) == alphaCodex
                      && store.legacyPreviewPick("claude", in: b) == bravoClaude && store.legacyPreviewPick("claude", in: c) == nil,
                      "\(format) \(moment): every saved preview pick is still there, unchanged")
                check([a, b, c].allSatisfy { store.savedConversation($0)?.teamOverrides == nil }, "\(format) \(moment): no room has an override")
                check(store.preferences.teammateDefaults == nil, "\(format) \(moment): no app default was created")
                check([a, b, c].allSatisfy { id in ["claude", "codex"].allSatisfy { store.effectiveSetting($0, in: id) == TeammateDefaults.resolve(override: nil, app: nil) } },
                      "\(format) \(moment): no preview pick is in effect; every room uses the provider's default")
            }
            untouched("after upgrade")

            // The Team panel shows Alpha's earlier pick to the person.
            func fixtureDetail(_ agent: String, _ models: [ConnectionModel]) -> ConnectionDetail {
                ConnectionDetail(agent: agent, installed: true, signedIn: true, account: "Fixture", model: "Fixture", effort: "Fixture", speed: "Standard", permissions: "Fixture", usage: [], models: models)
            }
            store.connectionDetails = [fixtureDetail("claude", [ConnectionModel(id: "fixture-opus", name: "Fixture Opus", efforts: ["low", "medium", "high"])]),
                                       fixtureDetail("codex", [ConnectionModel(id: "fixture-sol", name: "Fixture Sol", efforts: ["low", "medium"])])]
            let window = NSWindow(contentRect: offscreenRect(width: 1184, height: 1300), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.orderBack(nil)
            var panel: NSHostingView<TeamSettingsPanel>? = NSHostingView(rootView: TeamSettingsPanel(store: store, selected: .constant("claude")))
            panel!.frame = NSRect(x: 0, y: 0, width: 900, height: 450)
            window.contentView?.addSubview(panel!)
            spin(3)
            let panelText = visible(panel!)
            check(has(panelText, "Earlier preview pick") && has(panelText, "Fixture Opus · High"), "\(format): the Team panel still shows Alpha's earlier pick for Claude (Fixture Opus · High), on screen")
            check(has(panelText, "not in effect"), "\(format): the Team panel says the earlier pick is not in effect")
            check(has(panelText, "Provider default"), "\(format): the Team panel shows Claude following the provider's default")
            panel?.removeFromSuperview(); panel = nil; spin()
            untouched("after showing the Team panel")

            // Open the new Settings: every section, and every teammate's page.
            var settings: NSHostingView<UnifiedSettingsView>? = NSHostingView(rootView: UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: CGSize(width: 1184, height: 1300)))
            settings!.frame = NSRect(x: 0, y: 0, width: 1184, height: 1300)
            window.contentView?.addSubview(settings!)
            var teammatesText = ""
            for section in AppSettingsSection.allCases {
                SettingsNavigation.shared.show(section)
                spin(2)
                if section == .teammates {
                    for teammate in ["all", "eve", "claude", "codex"] {
                        SettingsNavigation.shared.teammate = teammate
                        spin(3)
                        if teammate == "claude" { teammatesText = visible(settings!) }
                    }
                }
            }
            check(has(teammatesText, "Default model") && has(teammatesText, "Followed in"), "\(format): Settings › Teammates › Claude shows the default model and the rooms list")
            check(has(teammatesText, "Earlier preview pick, not in effect: Fixture Opus · High"), "\(format): Settings shows Alpha's earlier pick, labelled not in effect")
            check(has(teammatesText, "Uses default"), "\(format): Settings says the rooms follow the default")
            check(has(teammatesText, "Sent on the next message") && has(teammatesText, "Each room keeps its session") && !has(teammatesText, "not wired yet") && !has(teammatesText, "doesn't send model, effort or speed"), "\(format): Settings says a choice is sent on the next message and the room keeps its session")
            settings?.removeFromSuperview(); settings = nil; spin()
            SettingsNavigation.shared.show(.general, teammate: "all")
            window.close()
            untouched("after opening every Settings section and teammate")
            store.connectionDetails = []

            // Saved state on disk after a save: still exactly what 9b9888f wrote.
            guard store.save() else { check(false, "\(format): save"); continue }
            let bodies: [[String: Any]]
            var preferences: [String: Any] = [:]
            if format == "json" {
                let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("workspace.json"))) as! [String: Any]
                bodies = raw["conversations"] as? [[String: Any]] ?? []
                preferences = raw["preferences"] as? [String: Any] ?? [:]
            } else {
                func query(_ sql: String) throws -> [String] {
                    let job = Process(); job.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
                    job.arguments = ["-readonly", root.appendingPathComponent("SQLite Library/Library.sqlite").path, sql]
                    let out = Pipe(); job.standardOutput = out; try job.run(); job.waitUntilExit()
                    return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
                }
                bodies = try query("select body from conversations").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
                let workspace = try query("select value from meta where key = 'workspace'").first ?? "{}"
                preferences = ((try? JSONSerialization.jsonObject(with: Data(workspace.utf8))) as? [String: Any])?["preferences"] as? [String: Any] ?? [:]
            }
            check(bodies.count == 3, "\(format): three saved rooms on disk")
            check(bodies.allSatisfy { $0["teamOverrides"] == nil }, "\(format): no saved room gained a teamOverrides key")
            check(!preferences.isEmpty && preferences["teammateDefaults"] == nil, "\(format): the saved preferences have no teammateDefaults key")
            func saved(_ title: String) -> [String: Any]? { bodies.first { $0["title"] as? String == title }?["teamSettings"] as? [String: Any] }
            check(saved(alpha)?["claude"] as? [String: String] == ["model": "fixture-opus", "effort": "high"]
                  && saved(alpha)?["codex"] as? [String: String] == ["model": "fixture-sol", "effort": "medium"]
                  && saved(bravo)?["claude"] as? [String: String] == ["speed": "fast"] && saved(charlie) == nil,
                  "\(format): the saved preview picks on disk are byte-for-byte the values 9b9888f saved")
            store.shutdown()
            store = nil
        }

        print("SettingsUpgradeTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
