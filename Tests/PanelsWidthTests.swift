import AppKit
import SwiftUI
import Foundation

// Panels round 3 (Nov 24): every drawer keeps its own width. Workbench, Future, Alexandria's library
// and Alexandria's page view each have a drag handle and remember their own width; dragging one
// never changes another. The real window (ConversationView) is drawn offscreen with synthetic rooms;
// no provider is contacted, nothing is sent and Jason's library is never opened.
// 1. First launch after the update: Future starts at the Workbench width Jason had, and both
//    Alexandria views at his Alexandria width.
// 2. Each drawer is dragged by its own grip's drag handlers (the saved widths are never set
//    directly), to four different widths; after each drag the other three are unchanged.
// 3. A narrow window shrinks every drawer for the moment only; widening brings each back to its own.
// 4. Quitting and reopening: this test quits, starts itself again as a new process, and the new
//    process finds the four widths.
// (Round 2's single-window check, Workbench dragged then narrowed and widened, is step 3 here for
// all four.)

@MainActor private final class PanelsWidthTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-panels-width-tests-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Panels fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class PanelsWidthWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct PanelsWidthTests {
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
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("PanelsWidth-" + UUID().uuidString)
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
        let store = ConversationStore(directory: root, transportFactory: { _, _ in PanelsWidthTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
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
        let reopened = ProcessInfo.processInfo.environment["SILKWIRE_WIDTH_PHASE"] == "reopen"
        let widthKeys = [WorkbenchLayout.widthKey, PanelWidths.futureKey, PanelWidths.alexandriaLibraryKey, PanelWidths.alexandriaPageKey]
        let keys = ["silo.deck.v1", "room.width.v1", "silo.width", "alexandria.mode", "alexandria.placement", "alexandria.drafts", PanelWidths.alexandriaLegacyKey, ThemeChoice.storageKey] + widthKeys
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        func restoreDefaults() { if !reopened { for (key, value) in saved { defaults.set(value, forKey: key) } } }
        defer { restoreDefaults() }
        defaults.removeObject(forKey: "alexandria.drafts")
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
                for window in NSApp.windows where window is PanelsWidthWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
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
        func mount(width: CGFloat, height: CGFloat) -> (PanelsWidthWindow, NSHostingView<AnyView>, AlexandriaState)? {
            AlexandriaState.initialDrawer = nil
            AgentTestWorkbench.drawerFrames = [:]
            let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
            host.appearance = NSAppearance(named: .darkAqua)
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = PanelsWidthWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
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

        // MARK: Measuring
        func drawn(_ view: String, in host: NSView, _ library: AlexandriaState) -> CGFloat {
            let (drawer, frame): (AlexandriaState.Drawer, String) = view == "workbench" ? (.workbench, "workbench") : view == "future" ? (.future, "future") : (.alexandria, "alexandria")
            AgentTestWorkbench.drawerFrames[frame] = nil
            if view == "alexandria.page" { library.show(page: guideID) } else { library.setDrawer(drawer, open: true) }
            settle(host)
            if view == "alexandria.page" { check(library.reading, "measuring alexandria.page: a page is open in Alexandria's reader") }
            if view == "alexandria.library" { check(!library.reading, "measuring alexandria.library: Alexandria shows its library, not a page") }
            let width = AgentTestWorkbench.drawerFrames[frame]?.width ?? 0
            library.setDrawer(drawer, open: false); settle(host)
            return width
        }
        let views = ["workbench", "future", "alexandria.library", "alexandria.page"]
        func savedWidths() -> [String: Double] {
            Dictionary(uniqueKeysWithValues: zip(views, widthKeys).map { ($0, defaults.double(forKey: $1)) })
        }
        func describe(_ widths: [String: CGFloat]) -> String { views.map { "\($0) \(Int(widths[$0] ?? 0))" }.joined(separator: ", ") }
        let goal: [String: CGFloat] = ["workbench": 760, "future": 640, "alexandria.library": 980, "alexandria.page": 1200]

        // MARK: 4. Reopened: a new process finds the four widths
        if reopened {
            guard let (window, host, library) = mount(width: 2300, height: 1100) else { throw nativeFailure("window not mounted after reopening") }
            let widths = Dictionary(uniqueKeysWithValues: views.map { ($0, drawn($0, in: host, library)) })
            print("    reopened: drawn \(describe(widths)); saved \(savedWidths())")
            for view in views {
                check(abs((widths[view] ?? 0) - goal[view]!) < 1 && abs(savedWidths()[view]! - Double(goal[view]!)) < 1,
                      "after quitting and reopening Silkwire, \(view) opens at its own width (\(Int(widths[view] ?? 0)) pt)")
            }
            unmount(window)
            print("\(checks - failures)/\(checks) checks passed")
            exit(failures > 0 ? 1 : 0)
        }

        // MARK: 1. First launch after the update
        // Jason's widths before the update: Workbench dragged to 700, Alexandria to 900. Future and
        // Alexandria's two views have no width of their own yet.
        defaults.set(700.0, forKey: WorkbenchLayout.widthKey)
        defaults.set(900.0, forKey: PanelWidths.alexandriaLegacyKey)
        defaults.removeObject(forKey: PanelWidths.futureKey); defaults.removeObject(forKey: PanelWidths.alexandriaPageKey)
        defaults.removeObject(forKey: PanelWidths.alexandriaLibraryKey)
        guard let (window, host, library) = mount(width: 2300, height: 1100) else { throw nativeFailure("window not mounted") }
        var widths = Dictionary(uniqueKeysWithValues: views.map { ($0, drawn($0, in: host, library)) })
        print("    first launch: drawn \(describe(widths)); saved \(savedWidths())")
        check(abs(widths["workbench"]! - 700) < 1 && abs(widths["future"]! - 700) < 1, "first launch: Future starts at Jason's Workbench width (both 700 pt)")
        // Beta 16: Alexandria's library opens as wide as Future and Forge; pages keep his Alexandria width.
        check(abs(widths["alexandria.library"]! - 700) < 1 && abs(widths["alexandria.page"]! - 900) < 1, "first launch: Alexandria's library starts at Future's width (700 pt), its pages at his Alexandria width (900 pt)")
        check(savedWidths() == ["workbench": 700, "future": 700, "alexandria.library": 700, "alexandria.page": 900], "first launch: each drawer now has its own saved width")

        // MARK: 2. Each drawer dragged by its own grip, to four different widths
        // The steps run each grip's own DragGesture handlers (onChanged, onEnded): SwiftUI's
        // DragGesture ignores synthetic mouse events in an offscreen window (round 2,
        // logs/drag-probe.log), so the mouse itself can't be moved here.
        for view in views {
            let drawer: AlexandriaState.Drawer = view == "workbench" ? .workbench : view == "future" ? .future : .alexandria
            if view == "alexandria.page" { library.show(page: guideID) } else { library.setDrawer(drawer, open: true) }
            settle(host)
            let before = savedWidths()
            guard let grip = AgentTestWorkbench.resizeDrag[view] else { check(false, "\(view) has a drag handle"); continue }
            check(true, "\(view) has a drag handle")
            let start = CGFloat(before[view]!), translation = start - goal[view]!   // left is negative and widens
            for step in 1...10 { (AgentTestWorkbench.resizeDrag[view] ?? grip).changed(translation * CGFloat(step) / 10); pump(0.05) }
            (AgentTestWorkbench.resizeDrag[view] ?? grip).ended()
            settle(host)
            library.setDrawer(drawer, open: false); settle(host)
            let after = savedWidths()
            print("    dragged \(view): saved \(after)")
            check(abs(after[view]! - Double(goal[view]!)) < 1, "dragging \(view)'s grip makes it \(Int(goal[view]!)) pt and saves that (\(Int(after[view]!)))")
            check(views.filter { $0 != view }.allSatisfy { after[$0] == before[$0] }, "dragging \(view) leaves the other three widths as they were")
        }
        widths = Dictionary(uniqueKeysWithValues: views.map { ($0, drawn($0, in: host, library)) })
        print("    wide window: drawn \(describe(widths))")
        check(views.allSatisfy { abs(widths[$0]! - goal[$0]!) < 1 }, "wide window: each drawer draws at its own width (\(describe(widths)))")

        // MARK: 3. Narrow window: each shrinks for now, then returns to its own width
        window.setContentSize(NSSize(width: 900, height: 1100)); settle(host)
        let narrow = Dictionary(uniqueKeysWithValues: views.map { ($0, drawn($0, in: host, library)) })
        print("    narrow (900 pt window): drawn \(describe(narrow)); saved \(savedWidths())")
        check(views.allSatisfy { narrow[$0]! > 0 && narrow[$0]! < goal[$0]! }, "narrow window: every drawer shrinks to fit (\(describe(narrow)))")
        check(views.allSatisfy { abs(savedWidths()[$0]! - Double(goal[$0]!)) < 1 }, "narrow window: the four saved widths don't change")
        window.setContentSize(NSSize(width: 2300, height: 1100)); settle(host)
        let back = Dictionary(uniqueKeysWithValues: views.map { ($0, drawn($0, in: host, library)) })
        print("    wide again: drawn \(describe(back))")
        for view in views { check(abs(back[view]! - goal[view]!) < 1, "wide again: \(view) comes back to its own width (\(Int(back[view]!)) pt)") }
        unmount(window)

        // MARK: 4. Quit and reopen
        defaults.synchronize()
        print("    quitting; reopening as a new process")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        child.environment = ProcessInfo.processInfo.environment.merging(["SILKWIRE_WIDTH_PHASE": "reopen"]) { $1 }
        let pipe = Pipe(); child.standardOutput = pipe; child.standardError = pipe
        try child.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        child.waitUntilExit()
        for line in output.split(separator: "\n") {
            if line.hasPrefix("PASS ") { checks += 1; print(line) }
            else if line.hasPrefix("FAIL: ") { checks += 1; failures += 1; print(line) }
            else if line.hasPrefix("    ") { print(line) }
        }
        check(child.terminationStatus == 0, "the reopened Silkwire process finished cleanly (exit \(child.terminationStatus))")
        restoreDefaults()

        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { print("\(failures) FAILED"); exit(1) }
        exit(0)
    }
}
