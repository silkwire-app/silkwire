import AppKit
import Foundation
import SwiftUI

// Polish 1 (Jason, Nov 30): before/after pictures of every surface the pass touches, in Midnight
// and Parchment. Written only against APIs 2b7d7e2 also has, so the same file draws the "before"
// pictures there. Synthetic library and fixture connector reports; no provider is contacted, and
// every window is parked off screen by AgentTestOffscreen (nothing on the real screen is captured).
//
// Pictures, per theme:
//   main             Collaboration open, sidebar (Agents/Rooms, room rows, the usage corner)
//   usage-refreshing the same window while an account check runs (the store's list is emptied)
//   workbench        the Workbench drawer's card list
//   room-options     the room settings panel open over the composer
//   team-panel       the Team panel for Claude in Collaboration (its last reply has a provider report)
//   settings-<page>  every Settings page
// SILKWIRE_POLISH_SHOTS=<folder> keeps the PNGs (otherwise a temporary folder).
// SILKWIRE_POLISH_VARIANT=bluer|bluest|lighter draws main and two Settings pages in Midnight only,
// with that palette variant (set in the volatile argument domain before any color is read).

@MainActor private final class PolishShotsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-polish-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Shots fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class PolishShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct PolishOneShotsTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let environment = ProcessInfo.processInfo.environment
        // The palette variant must be in place before any color is read (the palette reads it once).
        let variant = environment["SILKWIRE_POLISH_VARIANT"]
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        if let variant {
            if variant == "lighter" { arguments["silkwire.midnight.lighterTitles"] = true } else { arguments["silkwire.midnight.variant"] = variant }
        }
        // A steady text caret, so a blink can't make two runs' pictures differ.
        arguments["NSTextInsertionPointBlinkPeriodOn"] = 1_000_000; arguments["NSTextInsertionPointBlinkPeriodOff"] = 0
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)

        let files = FileManager.default
        let keep = environment["SILKWIRE_POLISH_SHOTS"]
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("polish-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? files.removeItem(at: shots) } }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("PolishOneShots-" + UUID().uuidString)
        let root = base.appendingPathComponent("Library")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        SetupModel.shared.reload()

        // MARK: Synthetic library
        let morning = Date(timeIntervalSinceReferenceDate: 816_879_600)
        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex", "grok"]; project.autoPlaceholder = false
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"
        team.createdAt = morning; team.updatedAt = morning.addingTimeInterval(900)
        var claudeReply = Message(author: "Claude", text: "The rooms plan is item 3 on Future. Two rooms side by side come first, then three.", state: "completed", createdAt: morning.addingTimeInterval(300))
        claudeReply.detail = "Selected: fixture-claude-model. Ran: fixture-claude-model · Fast"; claudeReply.unread = true
        var codexReply = Message(author: "Codex", text: "Checked the build: 12 of 12 room checks pass. Nothing is merged or installed.", state: "completed", createdAt: morning.addingTimeInterval(900))
        codexReply.unread = true
        team.messages = [
            Message(author: "Jason", text: "Morning. Where does the plan for rooms stand, and is there a page a new person can start from?", state: "sent", createdAt: morning),
            claudeReply, codexReply
        ]
        team.draft = "Eve, can you check this against what we promised on Future?"
        var rooms = [team]
        var roomIDs: [String: UUID] = [:]
        for (index, (agent, title)) in [("claude", "Claude"), ("eve", "Eve"), ("codex", "Codex"), ("grok", "Grok")].enumerated() {
            var room = Conversation(); room.projectID = project.id; room.title = title
            room.createdAt = morning.addingTimeInterval(Double(-3600 * (index + 1))); room.updatedAt = room.createdAt
            room.focusedAgent = agent; room.recipient = agent; room.roomMembers = [agent]
            if agent == "claude" {
                var reply = Message(author: "Claude", text: "Here's the summary you asked for.", state: "completed", createdAt: room.createdAt)
                reply.unread = true
                room.messages = [Message(author: "Jason", text: "Summarize the plan.", state: "sent", createdAt: room.createdAt), reply]
            }
            if agent == "codex" { room.draft = "Codex, one more check before lunch" }
            roomIDs[agent] = room.id
            rooms.append(room)
        }
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: team.id, conversations: rooms, projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in PolishShotsTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }

        // Workbench cards (synthetic): one waits on a teammate, one is Jason's to try, one is an
        // idea with an unfinished brief nobody owns, one is blocked, one is at review.
        let file = FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project.id)
        _ = try file.update { board in
            func card(_ id: String, _ title: String, _ status: FeatureStatus, owner: String?, brief: String, checks: [String]) -> FeatureItem {
                var item = FeatureItem(id: id, title: title, description: brief, acceptanceCriteria: checks, status: status, owner: owner, priority: .normal, originRoomID: team.id)
                if owner != nil { item.sendTo = owner }
                return item
            }
            var blocked = card("F000004", "Usage corner keeps its last reading", .ready, owner: "codex", brief: "What to build: the usage corner never blanks.", checks: ["Never blank"])
            blocked.dependencies = ["F000001"]
            let items = [card("F000001", "Make Workbench roomier", .building, owner: "claude", brief: "What to build: the room keeps its width.", checks: ["The room keeps its width"]),
                         card("F000002", "Stop button keeps the draft", .readyToTest, owner: "claude", brief: "What to build: Stop keeps the draft.", checks: ["The draft survives"]),
                         card("F000003", "A calmer sidebar", .proposed, owner: nil, brief: "", checks: []),
                         blocked,
                         card("F000005", "Search never opens on its own", .review, owner: "codex", brief: "What to build: search waits to be asked.", checks: ["Search stays closed"])]
            for item in items { board.record(item, replacing: nil, actor: "Jason", roomID: team.id, reason: "Created the card", at: morning.addingTimeInterval(-7200)) }
            board.nextID = 6
        }
        let presenter = WorkbenchPresenter.shared
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("app.silkwire.tests.polish-shots." + UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        presenter.pasteboard = pasteboard
        presenter.refresh(store)
        AgentTestWorkbench.recording = true

        func detail(_ agent: String, model: String, usage: [UsageWindow], checked: Date) -> ConnectionDetail {
            ConnectionDetail(agent: agent, installed: true, signedIn: true, account: "Fixture account (test data)", model: model, effort: "", speed: "",
                             permissions: "Trusted Staging: private edits, builds and tests", usage: usage, models: [], checkedAt: checked, accountStatus: .confirmed)
        }
        /// Puts the fixture's accounts and seats back right before every picture: Eve is writing in
        /// Collaboration, Grok is disconnected there, and Claude and Codex report weekly meters.
        func fixtureAccounts() {
            let now = Date(), checked = now.addingTimeInterval(-240)
            store.connectionDetails = [detail("eve", model: "fixture-gateway-model", usage: [], checked: checked),
                                       detail("claude", model: "fixture-claude-model", usage: [UsageWindow(label: "Weekly", remainingPercent: 62, resetsAt: nil)], checked: checked),
                                       detail("codex", model: "fixture-codex-model", usage: [UsageWindow(label: "Weekly", remainingPercent: 35, resetsAt: nil)], checked: checked)]
            store.connectionsCheckedAt = checked
            store.connectionsLoading = false
            store.seats["eve"] = Seat(state: "connected", message: "Connected", active: true, activity: "Replying", startedAt: now.addingTimeInterval(-60), lastEventAt: now.addingTimeInterval(-30))
            store.seats["claude"] = Seat(state: "connected", message: "Connected")
            store.seats["codex"] = Seat(state: "connected", message: "Connected")
            store.seats["grok"] = Seat(state: "disconnected", message: "Disconnected")
        }
        fixtureAccounts()
        UnifiedSettingsView.revisionForScreenshots = "polish1"

        let defaults = SilkwireDefaults.store
        let keys = ["silo.deck.v1", "room.width.v1", "silo.width", "alexandria.mode", WorkbenchLayout.widthKey, ThemeChoice.storageKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.set(SiloNavigator.encode(.init(openIDs: [team.id], focusedID: team.id)), forKey: "silo.deck.v1")
        defaults.set(600.0, forKey: "room.width.v1"); defaults.set(600.0, forKey: "silo.width")
        defaults.set("dock", forKey: "alexandria.mode")
        defaults.set(Double(WorkbenchLayout.defaultPanelWidth), forKey: WorkbenchLayout.widthKey)

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is PolishShotWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        /// The whole window (title bar included), at 2x, flattened onto the window's own background.
        func capture(_ window: NSWindow, _ name: String) -> Bool {
            guard let frameView = window.contentView?.superview else { return false }
            frameView.layoutSubtreeIfNeeded(); frameView.display()
            guard let bitmap = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return false }
            frameView.cacheDisplay(in: frameView.bounds, to: bitmap)
            guard let image = bitmap.cgImage else { return false }
            let width = image.width, height = image.height
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            var background = NSColor.windowBackgroundColor.cgColor
            window.effectiveAppearance.performAsCurrentDrawingAppearance { background = (window.backgroundColor ?? .windowBackgroundColor).usingColorSpace(.sRGB)?.cgColor ?? background }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let flat = context.makeImage(), let png = NSBitmapImageRep(cgImage: flat).representation(using: .png, properties: [:]) else { return false }
            do { try png.write(to: shots.appendingPathComponent(name + ".png")); return true } catch { return false }
        }

        let allThemes: [(name: String, choice: ThemeChoice, appearance: NSAppearance.Name)] = [("midnight", .midnight, .darkAqua), ("parchment", .parchment, .aqua)]
        let themes = variant == nil ? allThemes : [allThemes[0]]
        let prefix = variant.map { $0 + "-" } ?? ""
        var taken: [String] = []
        for theme in themes {
            let appearance = NSAppearance(named: theme.appearance)
            defaults.set(theme.choice.rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = appearance
            pump(1.0)
            func settle(_ host: NSView) { pump(0.3); NSApplication.shared.appearance = appearance; for _ in 0..<6 { host.layoutSubtreeIfNeeded(); pump(0.3) } }

            // MARK: Main window states
            let only = environment["SILKWIRE_POLISH_ONLY"]  // "settings": Settings pages only (quick looks)
            let states = only == "settings" ? [] : variant == nil ? ["main", "usage-refreshing", "workbench", "room-options"] : ["main"]
            for state in states {
                if store.conversation.id != team.id { _ = store.selectConversation(team.id) }
                AlexandriaState.initialDrawer = state == "workbench" ? .workbench : nil
                presenter.openCard = nil
                fixtureAccounts()
                let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications())))
                host.appearance = appearance
                host.frame = NSRect(x: 0, y: 0, width: 1440, height: 900)
                let window = PolishShotWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = appearance
                window.backgroundColor = SilkwireTheme.windowNSColor
                window.contentView = host
                window.orderFront(nil)
                settle(host)
                guard window.frame.maxX < 0 || window.frame.maxY < 0 else { throw nativeFailure("Shots window must stay off screen") }
                fixtureAccounts()
                if state == "room-options" { RoomUIBook.mounted?.ui(team.id).showOptions = true }
                if state == "usage-refreshing" {
                    // What refreshConnections does first, without contacting anything.
                    store.connectionsLoading = true; store.connectionDetails = []; store.connectionsCheckedAt = nil
                }
                for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) }
                let name = "\(prefix)\(theme.name)-\(state)"
                check(capture(window, name), "picture \(name)")
                taken.append(name)
                store.connectionsLoading = false
                RoomUIBook.mounted?.ui(team.id).showOptions = false
                window.orderOut(nil); window.contentView = nil; window.close()
                pump(0.2)
            }
            AlexandriaState.initialDrawer = nil

            // MARK: Team panel (Claude, in Collaboration)
            if variant == nil && only != "settings" {
                fixtureAccounts()
                let host = NSHostingView(rootView: TeamSettingsPanel(store: store, selected: .constant("claude")))
                host.appearance = appearance
                host.frame = NSRect(origin: .zero, size: NSSize(width: 760, height: 620))
                let window = PolishShotWindow(contentRect: host.bounds, styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.appearance = appearance
                window.contentView = host
                window.orderFront(nil)
                settle(host)
                let name = "\(theme.name)-team-panel"
                check(capture(window, name), "picture \(name)")
                taken.append(name)
                window.orderOut(nil); window.contentView = nil; window.close()
                pump(0.2)
            }

            // MARK: Settings: every page
            let sections: [AppSettingsSection] = variant == nil ? AppSettingsSection.allCases : [.general, .aboutYou]
            for section in sections {
                SettingsNavigation.shared.show(section, teammate: "all")
                fixtureAccounts()
                let size = NSSize(width: Double(environment["SILKWIRE_POLISH_SETTINGS_WIDTH"] ?? "") ?? 1184, height: 794)
                let host = NSHostingView(rootView: UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: size))
                host.appearance = appearance
                host.frame = NSRect(origin: .zero, size: size)
                let window = PolishShotWindow(contentRect: host.bounds, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.appearance = appearance
                window.contentView = host
                window.orderFront(nil)
                settle(host)
                fixtureAccounts(); for _ in 0..<2 { host.layoutSubtreeIfNeeded(); pump(0.3) }
                let name = "\(prefix)\(theme.name)-settings-\(section.rawValue)"
                check(capture(window, name), "picture \(name)")
                taken.append(name)
                window.orderOut(nil); window.contentView = nil; window.close()
                pump(0.2)
            }
        }
        NSApplication.shared.appearance = nil
        try (taken.joined(separator: "\n") + "\n").write(to: shots.appendingPathComponent("pictures.txt"), atomically: true, encoding: .utf8)
        print("Pictures in \(shots.path): \(taken.count)")
        print("PolishOneShotsTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
