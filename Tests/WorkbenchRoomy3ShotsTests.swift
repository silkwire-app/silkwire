import AppKit
import SwiftUI
import Foundation

// Before/after pictures for Workbench roomy round 3 (Nov 23). Written against APIs that exist on
// both e03818f (round 2) and the new build, so the same harness draws both. The real window
// (ConversationView) offscreen, in Midnight and Parchment, at the default panel (600 pt in a
// 1440×900 window) and the narrowest one (380 pt in a 1000×700 window):
//   building-top     a card Claude is building (sent): title, stages, status, Send to, brief
//   building-shots   the same card scrolled to Screenshots and Linked
//   review-shots     a card in Review with Jason's reference and Claude's result
//   ready-top        a Ready card not sent yet (Send and its note)
// SILKWIRE_WORKBENCH_ROOMY3_SHOTS=<folder> receives the PNGs. No provider is contacted.

@MainActor private final class Shots3Transport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-workbench-roomy3-shots-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Shots fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class Shots3Window: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct WorkbenchRoomy3ShotsTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        guard let shots = ProcessInfo.processInfo.environment["SILKWIRE_WORKBENCH_ROOMY3_SHOTS"] else { print("Set SILKWIRE_WORKBENCH_ROOMY3_SHOTS"); exit(2) }
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("WorkbenchRoomy3Shots-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"
        let authors = ["Jason", "Claude", "Codex"]
        for index in 0..<30 {
            let author: String = authors[index % 3]
            team.messages.append(Message(author: author, text: "Message \(index + 1) in the team room. Enough words to wrap onto a second line in a medium room.",
                                         state: author == "Jason" ? "sent" : "completed", createdAt: Date(timeIntervalSinceNow: Double(index - 100) * 60)))
        }
        var claudeRoom = Conversation(); claudeRoom.projectID = project.id; claudeRoom.title = "Claude · one on one"
        claudeRoom.focusedAgent = "claude"; claudeRoom.recipient = "claude"; claudeRoom.roomMembers = ["claude"]
        let sentID = UUID()
        claudeRoom.messages = [Message(id: sentID, author: "Jason", text: "Build it.\n\nWorkbench card F000001 · brief v1", state: "sent", createdAt: Date(timeIntervalSinceNow: -3600))]
        var codexRoom = Conversation(); codexRoom.projectID = project.id; codexRoom.title = "Codex · one on one"
        codexRoom.focusedAgent = "codex"; codexRoom.recipient = "codex"; codexRoom.roomMembers = ["codex"]
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team, claudeRoom, codexRoom], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in Shots3Transport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        let defaults = SilkwireDefaults.store
        let keys = ["silo.deck.v1", "room.width.v1", WorkbenchLayout.widthKey, ThemeChoice.storageKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.set(SiloNavigator.encode(.init(openIDs: [team.id], focusedID: team.id)), forKey: "silo.deck.v1")
        defaults.set(600.0, forKey: "room.width.v1")

        func png(_ color: NSColor) -> Data {
            let image = NSImage(size: NSSize(width: 320, height: 200))
            image.lockFocus(); color.setFill(); NSRect(x: 0, y: 0, width: 320, height: 200).fill()
            NSColor.white.setFill(); NSRect(x: 30, y: 30, width: 120, height: 60).fill(); image.unlockFocus()
            return NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
        }
        let file = FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project.id)
        let reference = try file.storeScreenshot(Attachment(name: "Jason sketch.png", mimeType: "image/png", data: png(.systemPurple)))
        var result = try file.storeScreenshot(Attachment(name: "Built panel.png", mimeType: "image/png", data: png(.systemTeal)))
        result.role = .result
        let brief = "What to build: Workbench opens over the chat as its own panel. It never squeezes the rooms: the room underneath keeps its width, its scroll spot and its draft.\n\nEach card says where its prompt goes, and the main button follows it."
        func card(_ id: String, _ title: String, _ status: FeatureStatus, owner: String? = nil, sendTo: String? = nil, reviewer: String? = nil) -> FeatureItem {
            var item = FeatureItem(id: id, title: title, description: brief, acceptanceCriteria: ["The room keeps its width", "The draft survives"],
                                   status: status, owner: owner, priority: .normal, originRoomID: team.id)
            item.sendTo = sendTo; item.reviewer = reviewer
            return item
        }
        // History, so "Brief by" has something true to say: Jason made the card, Claude wrote the brief.
        _ = try file.update { board in
            var building = card("F000001", "Make Workbench roomier", .building, owner: "claude", sendTo: "claude")
            building.sentPrompts = [FeatureSentPrompt(roomID: claudeRoom.id, messageID: sentID, to: "claude", version: 1, at: Date(timeIntervalSinceNow: -3600))]
            building.screenshots = [reference]
            var review = card("F000002", "Search never opens on its own", .review, owner: "claude", reviewer: "codex")
            review.screenshots = [reference, result]
            let ready = card("F000003", "Stop button keeps the draft", .ready, owner: "claude", sendTo: "claude")
            for item in [building, review, ready] {
                var blank = item; blank.description = ""
                board.record(blank, replacing: nil, actor: "Jason", roomID: team.id, reason: "Created the card", at: Date(timeIntervalSinceNow: -7200))
                board.record(item, replacing: blank, actor: "claude", roomID: team.id, reason: "Wrote the brief", at: Date(timeIntervalSinceNow: -7000))
            }
            board.nextID = 4
        }
        let presenter = WorkbenchPresenter.shared
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("app.silkwire.tests.workbench-roomy3-shots." + UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        presenter.pasteboard = pasteboard
        presenter.refresh(store)
        AgentTestWorkbench.recording = true

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is Shots3Window { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        var count = 0
        for (theme, dark) in [("midnight", true), ("parchment", false)] {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            defaults.set((dark ? ThemeChoice.midnight : .parchment).rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = appearance
            for (size, width, height, panel) in [("default", 1440.0, 900.0, WorkbenchLayout.defaultPanelWidth), ("narrowest", 1000.0, 700.0, WorkbenchLayout.minimumPanelWidth)] as [(String, CGFloat, CGFloat, CGFloat)] {
                defaults.set(Double(panel), forKey: WorkbenchLayout.widthKey)
                for (state, open, scroll) in [("building-top", "F000001", nil), ("building-shots", "F000001", "screenshots"), ("review-shots", "F000002", "screenshots"), ("ready-top", "F000003", nil)] as [(String, String, String?)] {
                    AlexandriaState.initialDrawer = .workbench
                    presenter.openCard = open
                    presenter.scrollTo = scroll
                    let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, dark ? .dark : .light)))
                    host.appearance = appearance
                    host.frame = NSRect(x: 0, y: 0, width: width, height: height)
                    let window = Shots3Window(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = appearance
                    window.contentView = host
                    window.orderFront(nil) // parked off every screen by AgentTestOffscreen
                    for _ in 0..<5 { host.layoutSubtreeIfNeeded(); pump(0.3) }
                    guard !NSApplication.shared.isActive, window.frame.maxX < 0 || window.frame.maxY < 0 else { throw nativeFailure("Shots window must stay off screen") }
                    if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: bitmap)
                        try files.createDirectory(atPath: shots, withIntermediateDirectories: true)
                        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: shots).appendingPathComponent("\(theme)-\(size)-\(state).png"))
                        count += 1
                    }
                    window.orderOut(nil); window.contentView = nil; window.close()
                    pump(0.2)
                }
            }
        }
        AlexandriaState.initialDrawer = nil
        NSApplication.shared.appearance = nil
        print("\(count) pictures written to \(shots)")
        exit(count == 16 ? 0 : 1)
    }
}
