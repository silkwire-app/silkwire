import AppKit
import SwiftUI
import Foundation

// Panels round 2 (Nov 24), fix 1 from Eve's review of Panels 1: Esc stays in its own window.
// The real window (ConversationView) is drawn offscreen twice, with a synthetic room; no provider is
// contacted, nothing is sent and Jason's library is never opened. Both windows have the same
// drawer open; Esc in one closes only that window's drawer, and the other window keeps its own Esc.
// Checked for Future (the brief's case), Workbench and Alexandria, pressing Esc in the second window
// first and then the other way round. This file runs unchanged on d24792f (where it fails) and on
// the fix (where it passes).

@MainActor private final class PanelsEscTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-panels-esc-tests-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Panels fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class PanelsEscWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct PanelsEscTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("PanelsEsc-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let shots: URL? = nil

        // MARK: Fixture: two rooms with long, wrapping messages
        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
        let long = "This message is deliberately long so it wraps across several lines in its column: if a panel ever pushed or squeezed the chats, these lines would rewrap and the words at each line's end would change, which is exactly what this picture is here to rule out."
        func room(_ title: String, agent: String?, lead: String) -> Conversation {
            var room = Conversation(); room.projectID = project.id; room.title = title
            if let agent { room.focusedAgent = agent; room.recipient = agent; room.roomMembers = [agent] }
            let authors = ["Jason", agent.map { $0.capitalized } ?? "Claude"]
            for index in 0..<14 {
                let author = authors[index % 2]
                let text = index == 11 ? long : "\(lead) message \(index + 1). Enough words here to wrap onto a second line in a room this wide."
                room.messages.append(Message(author: author, text: text, state: author == "Jason" ? "sent" : "completed", createdAt: Date(timeIntervalSinceNow: Double(index - 300) * 60)))
            }
            return room
        }
        let team = room("Collaboration", agent: nil, lead: "Team room")
        let claude = room("Claude · one on one", agent: "claude", lead: "Claude's room")
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team, claude], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in PanelsEscTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }

        // Something real in each panel: a Future page, two Alexandria pages and Workbench cards.
        let futureBody = try FutureMarkdown.encode(FuturePage(preamble: "# Future\n\n## North Stars\n\n- One window where the whole team works\n- Typing never waits on a reply\n",
                                                               items: [FutureItem(title: "Panels open one way", details: "Future, Workbench and Alexandria share one drawer."),
                                                                       FutureItem(title: "Typing stays smooth in long rooms", details: "No freeze while another room replies.")]))
        store.saveLibraryPage(id: UUID(), section: LibrarySection.shared.rawValue, title: "Future", body: futureBody, baseRevision: nil)
        let guideID = UUID()
        store.saveLibraryPage(id: guideID, section: LibrarySection.shared.rawValue, title: "How the team works",
                              body: "# How the team works\n\n## Rooms\n\nEach teammate has a room, and the team shares Collaboration.\n\n## Handoffs\n\nBuilders hand off a bundle, a diff and a report.", baseRevision: nil)
        store.saveLibraryPage(id: UUID(), section: LibrarySection.shared.rawValue, title: "Release notes", body: "# Release notes\n\nPanels open one way.", baseRevision: nil)
        let file = FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project.id)
        _ = try file.update { board in
            board.items = [FeatureItem(id: "F000001", title: "Panels open one way", description: "Future, Workbench and Alexandria open as the same drawer. See [How the team works](\(Alexandria.pageLink(id: guideID))).",
                                       acceptanceCriteria: ["The chats don't move"], status: .building, owner: "claude", priority: .high, originRoomID: team.id),
                           FeatureItem(id: "F000002", title: "Typing stays smooth", description: "No freeze while another room replies.",
                                       acceptanceCriteria: ["No hangs"], status: .review, owner: "claude", priority: .normal, originRoomID: team.id)]
            board.nextID = 3
        }
        let presenter = WorkbenchPresenter.shared
        presenter.refresh(store)

        let defaults = SilkwireDefaults.store
        let keys = ["silo.deck.v1", "room.width.v1", "silo.width", WorkbenchLayout.widthKey, "alexandria.readerWidth", "alexandria.mode", "alexandria.placement", "alexandria.drafts", ThemeChoice.storageKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        for key in [WorkbenchLayout.widthKey, "alexandria.readerWidth", "alexandria.drafts"] { defaults.removeObject(forKey: key) }
        defaults.set(SiloNavigator.encode(.init(openIDs: [team.id, claude.id], focusedID: team.id)), forKey: "silo.deck.v1")
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        AgentTestWorkbench.recording = true

        // MARK: Window helpers
        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is PanelsEscWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func settle(_ host: NSView) { for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) } }
        func bitmap(_ host: NSView) -> NSBitmapImageRep? {
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep
        }
        func save(_ rep: NSBitmapImageRep?, _ name: String) {
            guard let shots, let png = rep?.representation(using: .png, properties: [:]) else { return }
            try? png.write(to: shots.appendingPathComponent(name + ".png"))
        }
        /// Pixels that differ between two captures inside a rectangle (top-left points).
        func differing(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, in rect: CGRect, host: NSView) -> Int {
            let scale = CGFloat(a.pixelsWide) / host.bounds.width
            guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh, a.bytesPerRow == b.bytesPerRow,
                  a.bitsPerPixel == b.bitsPerPixel, let pa = a.bitmapData, let pb = b.bitmapData else { return Int.max }
            let bytes = a.bitsPerPixel / 8
            let x0 = max(0, Int(rect.minX * scale)), x1 = min(a.pixelsWide, Int(rect.maxX * scale))
            let y0 = max(0, Int(rect.minY * scale)), y1 = min(a.pixelsHigh, Int(rect.maxY * scale))
            guard x1 > x0, y1 > y0 else { return 0 }
            var count = 0, box = CGRect.null
            for y in y0..<y1 {
                let row = y * a.bytesPerRow
                for x in x0..<x1 where memcmp(pa + row + x * bytes, pb + row + x * bytes, bytes) != 0 {
                    count += 1; box = box.union(CGRect(x: CGFloat(x) / scale, y: CGFloat(y) / scale, width: 1, height: 1))
                }
            }
            if count > 0 { print("    differing pixels within \(Int(box.minX))–\(Int(box.maxX)) × \(Int(box.minY))–\(Int(box.maxY)) pt") }
            return count
        }
        func composer(_ room: UUID, _ window: NSWindow) -> AttachmentTextView? { ComposerFocus.field(for: room, in: window) }
        func post(_ characters: String, keyCode: UInt16, in window: NSWindow) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil, characters: characters,
                                                   charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode) else { continue }
                NSApp.postEvent(event, atStart: false)
            }
            pump(0.3)
        }
        struct Layout: Equatable { let width: CGFloat; let area: CGFloat; let columns: Int }
        func roomLayout() -> Layout { Layout(width: AgentTestWorkbench.roomWidth, area: AgentTestWorkbench.roomArea, columns: AgentTestWorkbench.roomColumns) }
        func mount(width: CGFloat, height: CGFloat) -> (PanelsEscWindow, NSHostingView<AnyView>, AlexandriaState)? {
            AlexandriaState.initialDrawer = nil
            AgentTestWorkbench.drawerFrames = [:]
            let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
            host.appearance = NSAppearance(named: .darkAqua)
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = PanelsEscWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            settle(host)
            guard !NSApplication.shared.isActive, window.frame.maxX < 0 || window.frame.maxY < 0, let library = AgentTestWorkbench.library else { return nil }
            return (window, host, library)
        }
        func unmount(_ window: NSWindow) { window.orderOut(nil); window.contentView = nil; window.close(); pump(0.3) }
        let panels: [(String, AlexandriaState.Drawer)] = [("future", .future), ("workbench", .workbench), ("alexandria", .alexandria)]
        func closeFrame(_ name: String) -> CGRect? {
            switch name {
            case "workbench": return AgentTestWorkbench.closeFrame
            default: return AgentTestWorkbench.shown[name + ".close"]
            }
        }

        func esc(_ window: NSWindow) {
            window.makeFirstResponder(nil); pump(0.2)
            print("    Esc in window \(window.windowNumber) (keyboard on \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "nothing"))")
            post("\u{1b}", keyCode: 53, in: window); pump(0.8)
        }

        // MARK: 1. Esc stays in its own window
        // One room per window: its composer is the team room's. (A second room's composer with live
        // panes off has no Esc action and crashes on Esc on d24792f too; reported, not fixed here.)
        defaults.set(600.0, forKey: "room.width.v1"); defaults.set(600.0, forKey: "silo.width")
        defaults.set(SiloNavigator.encode(.init(openIDs: [team.id], focusedID: team.id)), forKey: "silo.deck.v1")
        guard let (first, firstHost, firstLibrary) = mount(width: 1800, height: 1000) else { throw nativeFailure("first window not mounted") }
        guard let (second, secondHost, secondLibrary) = mount(width: 1800, height: 1000) else { throw nativeFailure("second window not mounted") }
        check(firstLibrary !== secondLibrary && first !== second, "two windows, each with its own drawer state")
        let both: [(NSWindow, NSView, AlexandriaState, String)] = [(first, firstHost, firstLibrary, "first"), (second, secondHost, secondLibrary, "second")]
        for (name, drawer) in [("Future", AlexandriaState.Drawer.future), ("Workbench", .workbench), ("Alexandria", .alexandria)] {
            for order in [[1, 0], [0, 1]] {
                for (window, host, library, _) in both { window.makeFirstResponder(nil); library.setDrawer(drawer, open: true); settle(host) }
                check(firstLibrary.drawer == drawer && secondLibrary.drawer == drawer, "\(name): open in both windows")
                let (pressed, _, pressedLibrary, pressedName) = both[order[0]]
                let (other, _, otherLibrary, otherName) = both[order[1]]
                esc(pressed)
                check(pressedLibrary.drawer == nil, "\(name): Esc in the \(pressedName) window closes its drawer")
                check(otherLibrary.drawer == drawer, "\(name): Esc in the \(pressedName) window leaves the \(otherName) window's drawer open")
                esc(other)
                check(otherLibrary.drawer == nil, "\(name): Esc in the \(otherName) window then closes its drawer too (it kept its own Esc)")
                for (window, host, library, _) in both where library.drawer != nil { library.setDrawer(drawer, open: false); window.makeFirstResponder(nil); settle(host) }
            }
        }
        unmount(second); unmount(first)
        defaults.set(SiloNavigator.encode(.init(openIDs: [team.id, claude.id], focusedID: team.id)), forKey: "silo.deck.v1")

        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { print("\(failures) FAILED"); exit(1) }
        exit(0)
    }
}
