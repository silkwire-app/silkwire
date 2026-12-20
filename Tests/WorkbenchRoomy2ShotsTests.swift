import AppKit
import SwiftUI
import Foundation

// Before/after pictures for Workbench roomy round 2 (Nov 22). Written against APIs that exist on
// both b533b68 (round 1) and the new build, so the same harness draws both. The real window
// (ConversationView) offscreen at Jason's default size (1440×900) and a narrow one (1000×700):
//   1-card-send      a card that goes to Claude (its buttons and note)
//   2-card-copy      a card that goes to CC1
//   3-after-send     right after the card's Send: the panel closed, Claude's room opened
// It also writes what the window did after Send: which composer has the keyboard and whether
// Claude's composer (and its whole column) is inside the visible rooms.
// SILKWIRE_WORKBENCH_ROOMY_SHOTS=<folder> receives the PNGs and after-send.txt. No provider is contacted.

@MainActor private final class Shots2Transport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-workbench-roomy2-shots-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Shots fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class KeyShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct WorkbenchRoomy2ShotsTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        guard let shots = ProcessInfo.processInfo.environment["SILKWIRE_WORKBENCH_ROOMY_SHOTS"] else { print("Set SILKWIRE_WORKBENCH_ROOMY_SHOTS"); exit(2) }
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("WorkbenchRoomy2Shots-" + UUID().uuidString)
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
        var codexRoom = Conversation(); codexRoom.projectID = project.id; codexRoom.title = "Codex · one on one"
        codexRoom.focusedAgent = "codex"; codexRoom.recipient = "codex"; codexRoom.roomMembers = ["codex"]
        codexRoom.draft = "Codex, about the Stop button — still thinking."
        var claudeRoom = Conversation(); claudeRoom.projectID = project.id; claudeRoom.title = "Claude · one on one"
        claudeRoom.focusedAgent = "claude"; claudeRoom.recipient = "claude"; claudeRoom.roomMembers = ["claude"]
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team, codexRoom, claudeRoom], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in Shots2Transport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        let defaults = SilkwireDefaults.store
        let keys = ["silo.deck.v1", "room.width.v1", "workbench.panelWidth.v1", ThemeChoice.storageKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.set(600.0, forKey: "room.width.v1")
        defaults.removeObject(forKey: "workbench.panelWidth.v1")
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)

        let brief = "Workbench opens over the chat as its own panel. It never squeezes the rooms: the room underneath keeps its width, its scroll spot and its draft.\n\nEach card says where its prompt goes, and the main button follows it."
        func card(_ id: String, _ title: String, _ status: String, owner: String? = nil, sendTo: String? = nil, text: String = "Synthetic card for the shots.") -> [String: Any] {
            var value: [String: Any] = ["id": id, "title": title, "description": text, "acceptanceCriteria": ["The room keeps its width", "The draft survives"],
                                        "status": status, "originRoomID": team.id.uuidString]
            if let owner { value["owner"] = owner }; if let sendTo { value["sendTo"] = sendTo }
            return value
        }
        let items = [card("F000001", "Make Workbench roomier", "Proposed", sendTo: "claude", text: brief),
                     card("F000002", "Status line words", "Ready", sendTo: "cc1"),
                     card("F000003", "Stop button keeps the draft", "Ready", owner: "codex")]
        let boardJSON: [String: Any] = ["schemaVersion": 1, "projectID": project.id.uuidString, "revision": 1, "nextID": 4, "items": items, "changes": []]
        let board = try JSONDecoder().decode(FeatureBoard.self, from: JSONSerialization.data(withJSONObject: boardJSON))
        _ = try FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project.id).update { $0 = board }
        let presenter = WorkbenchPresenter.shared
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("app.silkwire.tests.workbench-roomy2-shots." + UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        presenter.pasteboard = pasteboard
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
            for (state, open) in [("1-card-send", "F000001"), ("2-card-copy", "F000002"), ("3-after-send", "F000001")] {
                // Each size starts the same way: the team room open with Codex's room beside it.
                if state == "1-card-send" {
                    if store.conversation.id != team.id { _ = store.selectConversation(team.id) }
                    store.setDraft("", for: claudeRoom.id)
                    defaults.set(SiloNavigator.encode(.init(openIDs: [team.id, codexRoom.id], focusedID: team.id)), forKey: "silo.deck.v1")
                }
                AlexandriaState.initialDrawer = .workbench
                presenter.openCard = open
                let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
                host.frame = NSRect(x: 0, y: 0, width: width, height: height)
                let window = KeyShotWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true
                window.contentView = host
                window.orderFront(nil) // parked off every screen by AgentTestOffscreen
                for _ in 0..<5 { host.layoutSubtreeIfNeeded(); pump(0.3) }
                guard !NSApplication.shared.isActive, window.frame.maxX < 0 || window.frame.maxY < 0 else { throw nativeFailure("Shots window must stay off screen") }
                if state == "3-after-send" {
                    // What the card's main button does: Send, and on success the panel closes.
                    let item = presenter.board!.items.first { $0.id == "F000001" }!
                    if presenter.send(item, store: store) { AgentTestWorkbench.library?.setDrawer(.workbench, open: false) }
                    for _ in 0..<5 { host.layoutSubtreeIfNeeded(); pump(0.3) }
                    var line = "\(size) \(Int(width))×\(Int(height)) after Send: open room \(store.conversation.title)"
                    let focusedField = window.firstResponder as? NSView
                    let focusedRoom = ComposerFocus.focusedRoom(in: window)
                    line += " · keyboard in " + (focusedRoom == claudeRoom.id ? "Claude’s composer" : focusedRoom.map { id in store.conversations.first { $0.id == id }?.title ?? "another composer" } ?? (focusedField.map { String(describing: type(of: $0)) } ?? "nothing"))
                    if let field = ComposerFocus.field(for: claudeRoom.id, in: window), let box = field.enclosingScrollView {
                        var ancestor = box.superview, deck: NSScrollView?
                        while let view = ancestor { if let scroll = view as? NSScrollView { deck = scroll; break }; ancestor = view.superview }
                        if let deck {
                            let frame = box.convert(box.bounds, to: deck)
                            let shown = deck.bounds.width, visible = max(0, shown - AgentTestWorkbench.roomArea)
                            let inset = max(0, (AgentTestWorkbench.roomWidth - frame.width) / 2)
                            let column = frame.insetBy(dx: -inset, dy: 0)
                            let cut = max(0, visible - column.minX) + max(0, column.maxX - shown)
                            line += " · Claude’s column ≈ \(Int(column.minX - visible))–\(Int(column.maxX - visible)) of the \(Int(AgentTestWorkbench.roomArea)) pt room area"
                            line += cut > 0.5 ? " · \(Int(cut)) pt of it off screen" : " · fully in view"
                        }
                    } else { line += " · Claude’s composer isn’t on screen" }
                    print(line); report.append(line)
                }
                if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    try files.createDirectory(atPath: shots, withIntermediateDirectories: true)
                    try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: shots).appendingPathComponent("\(size)-\(state).png"))
                }
                window.orderOut(nil); window.contentView = nil; window.close()
                pump(0.2)
            }
        }
        AlexandriaState.initialDrawer = nil
        try report.joined(separator: "\n").appending("\n").write(to: URL(fileURLWithPath: shots).appendingPathComponent("after-send.txt"), atomically: true, encoding: .utf8)
        exit(0)
    }
}
