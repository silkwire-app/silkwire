import AppKit
import SwiftUI
import Foundation

// Before/after pictures for Workbench roomy (Nov 22). Written against APIs that exist on both
// 7bc92a7 and the new build, so the same harness draws both: the real window (ConversationView)
// offscreen at Jason's default size (1440×900) and a narrow one (1000×700), Workbench closed,
// open on the list, and open on a card with a full brief. It also prints the room's width each time.
// SILKWIRE_WORKBENCH_ROOMY_SHOTS=<folder> receives the PNGs. No provider is contacted.

@MainActor private final class ShotsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-workbench-roomy-shots-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Shots fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

@main struct WorkbenchRoomyShotsTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        guard let shots = ProcessInfo.processInfo.environment["SILKWIRE_WORKBENCH_ROOMY_SHOTS"] else { print("Set SILKWIRE_WORKBENCH_ROOMY_SHOTS"); exit(2) }
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("WorkbenchRoomyShots-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"
        let filler = "Enough words to wrap onto a second line in a medium room, the way a real reply does."
        let authors = ["Jason", "Claude", "Codex"]
        for index in 0..<40 {
            let author: String = authors[index % 3]
            team.messages.append(Message(author: author, text: "Message \(index + 1) in the team room. " + filler,
                                         state: author == "Jason" ? "sent" : "completed", createdAt: Date(timeIntervalSinceNow: Double(index - 100) * 60)))
        }
        team.draft = "Half-written note to the team — keep me."
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in ShotsTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        let defaults = SilkwireDefaults.store
        let keys = ["silo.deck.v1", "room.width.v1", "workbench.panelWidth.v1", ThemeChoice.storageKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.set(SiloNavigator.encode(.init(openIDs: [team.id], focusedID: team.id)), forKey: "silo.deck.v1")
        defaults.set(600.0, forKey: "room.width.v1")
        defaults.removeObject(forKey: "workbench.panelWidth.v1")
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)

        // Seeded as JSON so the same file builds on 7bc92a7, whose cards have no sendTo (it's ignored there).
        let brief = "Workbench opens over the chat as its own panel. It never squeezes the rooms: the room underneath keeps its width, its scroll spot and its draft, and closing the panel puts Jason back exactly where he was.\n\nThe panel's default width is comfortable for reading a full prompt, about seventy-five characters a line. Drag its left edge to make it wider or narrower; the width is remembered between launches.\n\nEach card says where its prompt goes. Send to names a teammate (Claude, Codex, Eve, Grok, Hedy) or an outside builder (CC1, CC2, Outside Codex, Claude.app), separate from who wrote the brief.\n\nThe main button follows Send to. For a teammate it opens their room with the prompt in the composer, unsent, and never over a draft already there. For an outside builder it copies the prompt. Neither one marks work as started."
        func card(_ id: String, _ title: String, _ status: String, owner: String? = nil, sendTo: String? = nil, reviewer: String? = nil, text: String = "Synthetic card for the shots.") -> [String: Any] {
            var value: [String: Any] = ["id": id, "title": title, "description": text, "acceptanceCriteria": ["The room keeps its width", "The draft survives"],
                                        "status": status, "originRoomID": team.id.uuidString]
            if let owner { value["owner"] = owner }; if let sendTo { value["sendTo"] = sendTo }; if let reviewer { value["reviewer"] = reviewer }
            return value
        }
        let items = [card("F000001", "Make Workbench roomier", "Proposed", sendTo: "claude", text: brief),
                     card("F000002", "Status line words", "Ready", sendTo: "cc1"),
                     card("F000003", "Stop button keeps the draft", "Ready", owner: "codex"),
                     card("F000004", "Onboarding polish", "Review", owner: "claude", reviewer: "eve")]
        let boardJSON: [String: Any] = ["schemaVersion": 1, "projectID": project.id.uuidString, "revision": 1, "nextID": 5, "items": items, "changes": []]
        let board = try JSONDecoder().decode(FeatureBoard.self, from: JSONSerialization.data(withJSONObject: boardJSON))
        let file = FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project.id)
        _ = try file.update { $0 = board }
        let presenter = WorkbenchPresenter.shared
        presenter.refresh(store)
        AgentTestWorkbench.recording = true

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        var report: [String] = []
        for (size, width, height) in [("default", 1440.0, 900.0), ("narrow", 1000.0, 700.0)] as [(String, CGFloat, CGFloat)] {
            for (state, drawer, open) in [("1-closed", false, nil), ("2-open-list", true, nil), ("3-open-card", true, "F000001")] as [(String, Bool, String?)] {
                AlexandriaState.initialDrawer = drawer ? .workbench : nil
                presenter.openCard = open
                let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
                host.frame = NSRect(x: 0, y: 0, width: width, height: height)
                let window = NSWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true
                window.contentView = host
                window.orderFront(nil) // parked off every screen by AgentTestOffscreen
                AgentTestWorkbench.roomWidth = 0
                for _ in 0..<5 { host.layoutSubtreeIfNeeded(); pump(0.3) }
                guard !NSApplication.shared.isActive, window.frame.maxX < 0 || window.frame.maxY < 0 else { throw nativeFailure("Shots window must stay off screen") }
                if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    try files.createDirectory(atPath: shots, withIntermediateDirectories: true)
                    try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: shots).appendingPathComponent("\(size)-\(state).png"))
                }
                let line = "\(size) \(Int(width))×\(Int(height)) \(state): room \(Int(AgentTestWorkbench.roomWidth)) pt in a \(Int(AgentTestWorkbench.roomArea)) pt area · sidebar \(store.preferences.sidebarVisible ? "shown" : "hidden")"
                print(line); report.append(line)
                window.orderOut(nil); window.contentView = nil; window.close()
                pump(0.2)
            }
        }
        AlexandriaState.initialDrawer = nil
        try report.joined(separator: "\n").appending("\n").write(to: URL(fileURLWithPath: shots).appendingPathComponent("widths.txt"), atomically: true, encoding: .utf8)
        exit(0)
    }
}
