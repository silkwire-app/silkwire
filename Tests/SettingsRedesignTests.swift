import AppKit
import Foundation
import SwiftUI
import Vision

// Settings redesign, step 1 (structure only): one Settings window with a grouped sidebar,
// Connections inside it as Teammates, and rules 1, 4, 5 and 6 checked on the drawn views.
// The views are drawn offscreen (never in front of Jason's windows) and read back with
// on-device OCR. With SILKWIRE_SETTINGS_SHOTS=<folder>, light and dark PNGs are written there.
// Synthetic library (the 9b9888f upgrade profile) and fixture catalogs; no provider is contacted.
/// A window origin well outside every display (the union of all screens), so a test window
/// never appears on Jason's desktop whatever his display layout.
@MainActor fileprivate func offscreenRect(width: CGFloat, height: CGFloat) -> NSRect {
    let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    let union = screens.isNull ? NSRect(x: 0, y: 0, width: 10000, height: 10000) : screens
    return NSRect(x: union.minX - 14000, y: union.minY - 14000, width: width, height: height)
}

@main struct SettingsRedesignTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func source(_ name: String) -> String { (try? String(contentsOfFile: "Sources/Silkwire/" + name, encoding: .utf8)) ?? "" }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        func spin(_ n: Int = 2) { for _ in 0..<n { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) } }
        func normalized(_ text: String) -> String { String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
        func has(_ text: String, _ phrase: String) -> Bool { text.contains(normalized(phrase)) }
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_SETTINGS_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true) }
        /// Draws the view, optionally saves it, and returns what OCR reads on it.
        func draw(_ view: NSView, _ name: String) -> String {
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
            if let shots, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? png.write(to: shots.appendingPathComponent(name + ".png")) }
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            return normalized((request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " "))
        }

        // MARK: Structure
        check(AppSettingsGroup.allCases.map(\.title) == ["You", "App", "Team", "Advanced"], "the sidebar groups are You, App, Team, Advanced")
        check(AppSettingsSection.teammates.group == .team && AppSettingsSection.allCases.filter { $0 == .teammates }.count == 1, "Teammates is one section, under Team")
        let app = source("SilkwireApp.swift"), settingsSource = source("MemorySettings.swift")
        check(!app.contains("ConnectionsView(") && !settingsSource.contains("ConnectionsView(") && !settingsSource.contains("TabView("), "no Connections sheet or tab bar is left: one Settings window")
        // Rule 1: no second model picker. Room choices stay in the Team panel; Settings has app defaults only.
        // Redesign 4: the overview is ConnectionsView.swift and each teammate's page is TeammatePage.swift.
        let defaultsView = source("TeammateDefaultsView.swift"), teammatesView = source("ConnectionsView.swift") + source("TeammatePage.swift")
        check(!defaultsView.contains("setRoomOverride") && !defaultsView.contains("setTeamSetting") && !teammatesView.contains("setRoomOverride") && !teammatesView.contains("setTeamSetting"), "rule 1: Settings never sets a room's model; only the Team panel does")
        check(source("TeamPanel.swift").contains("store.useAppDefault(nil, for: agent, in: room)") && !teammatesView.contains("useAppDefault"), "rule 1: only the room's Team panel resets a room's saved choices")
        // Rule 3: sign-in and connection actions are the Connections panel's own calls, unchanged.
        // Room actions moved to the Team panel (redesign 4); sign-in and install stay on the page.
        for call in ["setup.signIn(agent)", "installer.request(agent)", "store.refreshConnections()", "store.disconnectEverywhere(agent)", "grokSetup.connect()"] {
            check(teammatesView.contains(call), "rule 3: the teammate page keeps the Connections call \(call)")
        }
        let panelSource = source("TeamPanel.swift"), projects = source("ProjectsSettingsSections.swift")
        for call in ["store.retryTeammate(agent, in: roomID)", "store.stopTeammate(agent, in: roomID)", "store.stopPrevious(agent)", "store.disconnectAgent(agent)", "store.startNewSession(agent, in: roomID)", "store.setLocalRoomMember(who, included: included)"] {
            check(panelSource.contains(call), "rule 3: the room's Team panel makes the room call \(call)")
        }
        check(projects.contains("store.addTeammateFromConnections(agent)") && projects.contains("store.verifyAccess(folder, agent: who)"), "rule 3: Add to Project and Verify access moved to Projects")
        // Rule 4: no sample lists anywhere.
        let catalog = source("TeamSettings.swift")
        check(!["GPT-6.1 Sol", "Fable 5.1", "Opus 5.5", "Sonnet 5.5", "codexSamples", "claudeSamples"].contains { catalog.contains($0) }, "rule 4: no sample model list is left in the catalog")
        check(TeamSettingsCatalog.choices(for: "codex", detail: nil).models.isEmpty && TeamSettingsCatalog.choices(for: "claude", detail: nil).models.isEmpty, "rule 4: nothing reported means no models offered")
        // Rule 5: remote teammates get no Computer-control switch.
        let computer = source("ComputerSettingsView.swift")
        // Beta safe defaults: the switches come from the store's seat list, which skips remote teammates.
        check(computer.contains("ForEach(seats, id: \\.self) { agent in\n                    Toggle(\"\\(names[agent] ?? agent) may control this Mac\"") && source("MemorySettings.swift").contains("ComputerSettingsView(center: center, seats: store.computerControlSeats)") && source("ConversationStore.swift").contains("addedTeammates.filter { !RemoteTeammatePolicy.isRemote($0) }") && source("ConversationStore.swift").contains("case \"eve\": return localOpenClawAdded"), "rule 5: the only Computer-control switches skip remote teammates")
        check(source("TeammatePage.swift").contains("if let center = store.computer, !isRemote"), "rule 5: a teammate page mirrors the Computer-control switch, never for a remote teammate")
        // Rule 6: plain words at readable size.
        check(ConnectorStatus.allCases.map(TeammateStatusCopy.account) == ["Not installed on this Mac", "Installed · account not checked", "Signed out", "Signed in", "Couldn't check the account", "Different account type · no API fallback"], "rule 6: account status is in plain words")
        check(!defaultsView.contains(".caption") && !defaultsView.contains("size: 9") && !defaultsView.contains("size: 10"), "rule 6: the app-default card uses no caption-size text")
        check(!source("ConnectionsView.swift").contains(".caption") && !source("TeammatePage.swift").contains(".caption"), "rule 6: the overview and teammate pages use no caption-size text")

        // MARK: Drawn views, from the 9b9888f profile
        let fixture = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Tests/Fixtures/SettingsUpgrade-9b9888f/json/workspace.json")
        let root = try NativeTemporaryDirectory.createWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.copyItem(at: fixture, to: root.appendingPathComponent("workspace.json"))
        let store = ConversationStore(directory: root)
        guard store.storageError == nil, let bravo = store.conversations.first(where: { $0.title == "Bravo" })?.id else { throw nativeFailure("the fixture library did not open") }
        let hedy = RemoteOpenClawConnection(name: "Hedy", host: "", user: "", localPort: 0, privateKeyPath: "", knownHostsPath: "", personalEndpoint: "wss://hedy.synthetic.invalid/")
        RemoteOpenClawCatalog.records = [hedy]
        defer { RemoteOpenClawCatalog.records = [] }
        func fixtureDetail(_ agent: String, _ models: [ConnectionModel], status: ConnectorStatus) -> ConnectionDetail {
            ConnectionDetail(agent: agent, installed: true, signedIn: status == .confirmed, account: "Fixture account (test data)", model: "fixture-default", effort: "medium", speed: "standard", permissions: "Fixture", usage: [], models: models, accountStatus: status)
        }
        // Claude reports a fixture catalog; Codex reports none (so its list must say not reported).
        store.connectionDetails = [fixtureDetail("claude", [ConnectionModel(id: "fixture-opus", name: "Fixture Opus", efforts: ["low", "medium", "high", "xhigh"]), ConnectionModel(id: "fixture-sonnet", name: "Fixture Sonnet", efforts: ["low", "medium", "high"])], status: .confirmed),
                                   fixtureDetail("codex", [], status: .notChecked)]
        store.connectionsCheckedAt = Date(timeIntervalSinceReferenceDate: 805_000_000)
        // An app default and one room override, so the rooms list shows both kinds.
        _ = store.setAppDefault("fixture-sonnet", .model, for: "claude")
        store.setRoomOverride("low", .effort, for: "claude", in: bravo)
        store.setRoomOverride("fast", .speed, for: "eve", in: bravo)

        let window = NSWindow(contentRect: offscreenRect(width: 1184, height: 1300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            let host = NSHostingView(rootView: UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: CGSize(width: 1184, height: 1300)))
            host.frame = NSRect(x: 0, y: 0, width: 1184, height: 1300)
            window.contentView?.addSubview(host)

            SettingsNavigation.shared.show(.teammates, teammate: "claude"); spin(4)
            let claude = draw(host, "settings-teammates-claude-\(mode)")
            check(has(claude, "You") && has(claude, "App") && has(claude, "Team") && has(claude, "Advanced") && has(claude, "Teammates") && has(claude, "Permissions"), "\(mode): the grouped sidebar is drawn")
            check(has(claude, "Teammates") && has(claude, "Signed in") && has(claude, "Account") && has(claude, "Every room"), "\(mode): Claude's page: back to Teammates, one account status, its scope")
            check(has(claude, "Default model") && has(claude, "Every room, unless a room overrides it") && has(claude, "Sent on the next message") && !has(claude, "not wired yet"), "\(mode): Claude's default model is sent on the next message")
            check(has(claude, "Own choice: Low") && has(claude, "Each room keeps its session") && !has(claude, "Saved for later"), "\(mode): Bravo's own effort is shown as its choice, and every room keeps its session")
            check(!claude.contains(normalized("this room")), "\(mode): Settings never says 'this room'")

            SettingsNavigation.shared.show(.teammates, teammate: "codex"); spin(4)
            let codex = draw(host, "settings-teammates-codex-\(mode)")
            check(has(codex, "Not checked yet") && has(codex, "Sign in with ChatGPT"), "\(mode): an unchecked account says so and offers sign-in")

            SettingsNavigation.shared.show(.teammates, teammate: hedy.agent); spin(4)
            let remote = draw(host, "settings-teammates-hedy-\(mode)")
            check(has(remote, "Hedy") && has(remote, "OpenClaw"), "\(mode): Hedy's page is drawn")
            check(!has(remote, "control this Mac"), "\(mode): rule 5: Hedy's page has no Computer-control switch")
            check(has(remote, "Set in Hedy's gateway") && has(remote, "Model, effort and speed") && !has(remote, "not wired yet"), "\(mode): Hedy's model, effort and speed are set in her gateway")

            SettingsNavigation.shared.show(.teammates, teammate: "eve"); spin(4)
            let eve = draw(host, "settings-teammates-eve-\(mode)")
            let eveName = names["eve"] ?? "Eve"
            check(has(eve, "Set in \(eveName)'s gateway") && has(eve, "Model, effort and speed") && !has(eve, "Saved for later") && !has(eve, "not wired yet"), "\(mode): Eve's page: model, effort and speed are set in her gateway")

            SettingsNavigation.shared.show(.teammates, teammate: "all"); spin(4)
            let all = draw(host, "settings-teammates-all-\(mode)")
            check(has(all, "Teammates") && has(all, "Usage in the sidebar") && has(all, "OpenClaw") && has(all, "Anthropic"), "\(mode): the overview is drawn, grouped by provider")
            check(has(all, "Provider default") && has(all, "Set in") && !has(all, "not wired yet"), "\(mode): the overview names the provider default and where a gateway teammate is set")

            SettingsNavigation.shared.show(.permissions); spin(3)
            let permissions = draw(host, "settings-permissions-\(mode)")
            check(has(permissions, "Computer control") && !has(permissions, "Hedy may control this Mac"), "\(mode): rule 5: Permissions has no switch for Hedy")

            SettingsNavigation.shared.show(.general); spin(3)
            _ = draw(host, "settings-general-\(mode)")
            host.removeFromSuperview(); spin()

            // The room's Team panel (redesign 4): Alpha, Claude. Status, this room's saved choices, and
            // the earlier preview pick shown as not in effect.
            let panel = NSHostingView(rootView: TeamSettingsPanel(store: store, selected: .constant("claude")))
            panel.frame = NSRect(x: 0, y: 0, width: 760, height: 560)
            window.contentView?.addSubview(panel); spin(3)
            let team = draw(panel, "team-panel-alpha-claude-\(mode)")
            check(has(team, "Team in Alpha") && has(team, "This room only") && has(team, "Model, effort and speed"), "\(mode): the Team panel names the room and its scope")
            check(has(team, "For the next reply") && has(team, "Sent on the next message") && has(team, "This room keeps its session") && !has(team, "not wired yet"), "\(mode): the Team panel says what's in effect and that the room keeps its session")
            check(has(team, "Earlier preview pick") && has(team, "not in effect"), "\(mode): the Team panel shows the earlier preview pick as not in effect")
            if !has(team, "Earlier preview pick") { print("OCR read: " + team) }
            panel.removeFromSuperview(); spin()

            let evePanel = NSHostingView(rootView: TeamSettingsPanel(store: store, selected: .constant("eve"), room: bravo))
            evePanel.frame = NSRect(x: 0, y: 0, width: 760, height: 560)
            window.contentView?.addSubview(evePanel); spin(3)
            let eveTeam = draw(evePanel, "team-panel-bravo-eve-\(mode)")
            check(has(eveTeam, "Team in Bravo") && has(eveTeam, "Set in \(names["eve"] ?? "Eve")'s gateway") && has(eveTeam, "Managed by OpenClaw") && !has(eveTeam, "Saved for later"), "\(mode): Eve's panel in Bravo says the gateway sets model, effort and speed")
            if !has(eveTeam, "gateway") { print("OCR read: " + eveTeam) }
            evePanel.removeFromSuperview(); spin()
        }
        window.close()
        SettingsNavigation.shared.show(.general, teammate: "all")
        if let shots { print("Screenshots: " + shots.path) }

        print("SettingsRedesignTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
