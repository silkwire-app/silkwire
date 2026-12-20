import AppKit
import SwiftUI
import Foundation

// Panels 1 (Nov 24): Future, Workbench and Alexandria open one way, as the same drawer over the
// chat columns, right next to the rail. The real window (ConversationView) is drawn offscreen with
// two synthetic rooms open side by side; no provider is contacted and nothing is sent.
//   1. Each drawer sits in the same place: under the room header, beside the rail, above the
//      bottom edge. Future starts at Workbench's width; Alexandria is its (wider) Dock width. Since
//      Panels round 3 each drawer keeps its own width.
//   2. The chats underneath don't move, resize or rewrap: the rooms keep their measured width and
//      the visible part of the window left of the drawer is pixel-for-pixel the same as closed.
//   3. No display options: Alexandria has no Peek/Dock/Drawer/Below/Full; a saved choice is dropped
//      quietly and opens as the drawer. A page reads in the same drawer.
//   4. Esc closes each panel and the keyboard goes back to the draft (which is unchanged).
//      A Workbench card link still opens Alexandria, in the same place.
//   5. Narrow windows: the drawer shrinks, the rooms don't, and Close stays inside the window.
// A capture that can't be taken fails the test, naming the drawer (Panels round 2);
// SILKWIRE_PANELS_DROP_CAPTURE=<future|workbench|alexandria> drops one to prove it.
// SILKWIRE_PANELS_SHOTS=<folder> receives the four proof pictures (closed, Future, Workbench, Alexandria).

@MainActor private final class PanelsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-panels-one-tests-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Panels fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class PanelsWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct PanelsOneTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let environment = ProcessInfo.processInfo.environment
        let shots = environment["SILKWIRE_PANELS_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        // Proof that a missing capture fails: SILKWIRE_PANELS_DROP_CAPTURE=<drawer> throws that drawer's capture away.
        let dropCapture = environment["SILKWIRE_PANELS_DROP_CAPTURE"]
        let files = FileManager.default
        if let shots { try files.createDirectory(at: shots, withIntermediateDirectories: true) }
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("PanelsOne-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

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
        let store = ConversationStore(directory: root, transportFactory: { _, _ in PanelsTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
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
        let keys = ["silo.deck.v1", "room.width.v1", "silo.width", WorkbenchLayout.widthKey, "alexandria.readerWidth", PanelWidths.futureKey, PanelWidths.alexandriaPageKey, "alexandria.mode", "alexandria.placement", "alexandria.drafts", ThemeChoice.storageKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        for key in [WorkbenchLayout.widthKey, "alexandria.readerWidth", PanelWidths.futureKey, PanelWidths.alexandriaPageKey, "alexandria.drafts"] { defaults.removeObject(forKey: key) }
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
                for window in NSApp.windows where window is PanelsWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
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
        func mount(width: CGFloat, height: CGFloat) -> (PanelsWindow, NSHostingView<AnyView>, AlexandriaState)? {
            AlexandriaState.initialDrawer = nil
            AgentTestWorkbench.drawerFrames = [:]
            let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
            host.appearance = NSAppearance(named: .darkAqua)
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = PanelsWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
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

        // MARK: 1–2. Same drawer, same place; the chats don't move (the proof pictures)
        // Two 760-pt rooms in a 2300-pt window: every drawer overlaps the second room and the gap
        // between the two rooms (the chat divider) stays in view to the drawer's left.
        defaults.set(760.0, forKey: "room.width.v1"); defaults.set(760.0, forKey: "silo.width")
        guard let (window, host, library) = mount(width: 2300, height: 1100) else { throw nativeFailure("window not mounted") }
        let draft = "My half-written draft stays exactly as it is"
        guard let field = composer(team.id, window) else { throw nativeFailure("the team room's composer is not on screen") }
        window.makeFirstResponder(field); field.insertText(draft, replacementRange: field.selectedRange())
        // Let the draft save, so the sidebar's "Draft" label is in the closed picture too.
        pump(2.5); settle(host)
        let closedLayout = roomLayout()
        print("Rooms closed: \(closedLayout.columns) columns, \(Int(closedLayout.width)) pt each, in \(Int(closedLayout.area)) pt")
        check(closedLayout.columns == 2 && closedLayout.width == 760, "two rooms open side by side at 760 pt")
        // The caret blinks; captures are taken with the keyboard parked on the window.
        window.makeFirstResponder(nil); pump(0.3)
        guard let closedShot = bitmap(host) else { throw nativeFailure("couldn't capture the window with every panel closed, so no drawer could be compared") }
        save(closedShot, "1-closed")
        let bounds = host.bounds
        var frames: [String: CGRect] = [:]
        for (index, (name, drawer)) in panels.enumerated() {
            window.makeFirstResponder(field); field.setSelectedRange(NSRange(location: (field.string as NSString).length, length: 0)); pump(0.2)
            library.toggleDrawer(drawer)   // as the rail button does
            settle(host)
            guard let frame = AgentTestWorkbench.drawerFrames[name] else { check(false, "\(name): drawer drawn"); continue }
            frames[name] = frame
            print("    \(name): drawer \(Int(frame.minX))–\(Int(frame.maxX)) × \(Int(frame.minY))–\(Int(frame.maxY)) (\(Int(frame.width)) pt wide)")
            check(abs(frame.maxX - (bounds.width - WorkbenchLayout.railWidth - PanelDrawer.edgeGap)) < 1, "\(name): the drawer's right edge sits next to the rail")
            check(abs(frame.maxY - (bounds.height - PanelDrawer.edgeGap)) < 1, "\(name): the drawer runs to just above the window's bottom edge")
            check(roomLayout() == closedLayout, "\(name): the rooms keep their width (\(Int(roomLayout().width)) pt) and area while it's open")
            window.makeFirstResponder(nil); pump(0.3)
            // Panels round 2 (Eve): a drawer that can't be captured fails, it is never skipped.
            guard name != dropCapture, let open = bitmap(host) else { check(false, "\(name): couldn't capture the window with the \(name) drawer open, so the chats couldn't be compared"); continue }
            save(open, "\(index + 2)-\(name)-open")
            // Everything left of the drawer (and its shadow): the sidebar, both headers, the first room
            // in full and the start of the second room, gap included.
            let left = CGRect(x: 0, y: 0, width: frame.minX - 40, height: bounds.height)
            let changed = differing(closedShot, open, in: left, host: host)
            check(changed == 0, "\(name): the chats left of the drawer are pixel-for-pixel as they were closed (\(changed) pixels differ)")
            // A blank or stale capture would compare equal too: the drawer itself must be in the picture.
            let drawn = differing(closedShot, open, in: frame.insetBy(dx: 20, dy: 20), host: host)
            check(drawn > 0 && drawn != Int.max, "\(name): the capture shows the \(name) drawer (\(drawn == Int.max ? "captures not comparable" : "\(drawn) pixels changed"))")
            check(frame.minX - 40 > 14 + 760 + 14, "\(name): the first room and the gap after it stay in view")
            check(AlexandriaPanel.mounted.count == (name == "alexandria" ? 1 : 0), "\(name): \(AlexandriaPanel.mounted.count) Alexandria view on screen")
            if let close = closeFrame(name) { check(frame.contains(close) && bounds.contains(close), "\(name): Close is inside the drawer and the window") }
            else { check(false, "\(name): Close drawn") }
            // Esc from the panel (the keyboard on the panel, not in a text field) closes it, and the
            // keyboard goes back to the draft.
            post("\u{1b}", keyCode: 53, in: window)
            pump(0.8)
            check(library.drawer == nil, "\(name): Esc closes it")
            check(window.firstResponder === field && field.string == draft, "\(name): closing puts the cursor back in the draft, unchanged")
        }
        if let future = frames["future"], let workbench = frames["workbench"], let alexandria = frames["alexandria"] {
            check(future == workbench, "Future and Workbench are the same drawer: same place, same size (\(Int(future.width)) pt)")
            check(abs(workbench.width - WorkbenchLayout.defaultPanelWidth) < 1, "Workbench keeps its width (\(Int(workbench.width)) pt)")
            check(abs(alexandria.width - SiloLayout.defaultReaderWidth) < 1 && alexandria.width > workbench.width, "Alexandria keeps its Dock width (\(Int(alexandria.width)) pt), wider than the other two")
            check(alexandria.minY == workbench.minY && alexandria.maxY == workbench.maxY && alexandria.maxX == workbench.maxX, "Alexandria's drawer has the same top, bottom and right edge")
        }

        // Panels round 3 (Jason): each drawer keeps its own width, so a wider Workbench leaves Future
        // as it was (PanelsWidthTests drags all four).
        defaults.set(720.0, forKey: WorkbenchLayout.widthKey); pump(0.2)
        library.setDrawer(.future, open: true); settle(host)
        check(abs((AgentTestWorkbench.drawerFrames["future"]?.width ?? 0) - WorkbenchLayout.defaultPanelWidth) < 1, "Future keeps its own width when Workbench is wider (\(Int(AgentTestWorkbench.drawerFrames["future"]?.width ?? 0)) pt)")
        library.setDrawer(.future, open: false); settle(host)
        defaults.removeObject(forKey: WorkbenchLayout.widthKey)

        // MARK: 3. Alexandria: one way to open; pages read in the same drawer
        library.setDrawer(.alexandria, open: true); settle(host)
        let home = AgentTestWorkbench.drawerFrames["alexandria"]
        library.show(page: guideID); settle(host)
        check(library.reading && library.drawer == .alexandria && AgentTestWorkbench.drawerFrames["alexandria"] == home, "a page reads in the same drawer, same place and size")
        check(AlexandriaPanel.mounted.count == 1 && roomLayout() == closedLayout, "still one Alexandria view, and the rooms are untouched")
        library.setDrawer(.alexandria, open: false); settle(host)

        // A Workbench card link opens Alexandria, in the same drawer; Esc then puts the keyboard back.
        window.makeFirstResponder(field); pump(0.2)
        library.setDrawer(.workbench, open: true); presenter.openCard = "F000001"; settle(host)
        check(library.open(link: URL(string: Alexandria.pageLink(id: guideID))!, pages: store.libraryPages), "the card's link is an Alexandria link")
        settle(host)
        check(library.drawer == .alexandria && library.screen == .page(guideID) && AgentTestWorkbench.drawerFrames["alexandria"] == home, "a Workbench card link opens the page in Alexandria's drawer")
        window.makeFirstResponder(nil); post("\u{1b}", keyCode: 53, in: window); pump(0.8)
        check(library.drawer == nil && window.firstResponder === field, "Esc closes Alexandria and the keyboard goes back to the draft")
        presenter.openCard = nil
        unmount(window)

        // Old choices quietly become the drawer.
        for (mode, placement) in [("peek", "full"), ("below", "dock"), ("dock", "dock"), ("drawer", "full")] {
            defaults.set(mode, forKey: "alexandria.mode"); defaults.set(placement, forKey: "alexandria.placement")
            guard let (window, host, library) = mount(width: 2300, height: 1100) else { throw nativeFailure("window not mounted") }
            check(defaults.object(forKey: "alexandria.mode") == nil && defaults.object(forKey: "alexandria.placement") == nil, "saved \(mode)/\(placement): the old choice is dropped")
            library.setDrawer(.alexandria, open: true); settle(host)
            check(AgentTestWorkbench.drawerFrames["alexandria"] == home && AlexandriaPanel.mounted.count == 1, "saved \(mode)/\(placement): Alexandria opens as the drawer")
            library.show(page: guideID); settle(host)
            check(AgentTestWorkbench.drawerFrames["alexandria"] == home && roomLayout() == closedLayout, "saved \(mode)/\(placement): a page reads in the drawer; the rooms keep their place")
            library.setDrawer(.alexandria, open: false)
            unmount(window)
        }
        let source = (try? String(contentsOfFile: "Sources/Silkwire/AlexandriaView.swift", encoding: .utf8)) ?? ""
        check(!source.isEmpty && !["\"Peek\"", "\"Dock\"", "\"Below\"", "\"Drawer\"", "Text(\"Full\")", "Read in"].contains(where: source.contains), "Alexandria's header has no display menu or Full/Dock switch")

        // MARK: 5. Narrow windows: the drawer shrinks, the rooms don't, Close stays visible
        for (width, height) in [(1440.0, 900.0), (1000.0, 700.0), (840.0, 650.0)] as [(CGFloat, CGFloat)] {
            defaults.set(600.0, forKey: "room.width.v1"); defaults.set(600.0, forKey: "silo.width")
            guard let (window, host, library) = mount(width: width, height: height) else { throw nativeFailure("window not mounted") }
            let closed = roomLayout()
            for (name, drawer) in panels {
                library.setDrawer(drawer, open: true); settle(host)
                guard let frame = AgentTestWorkbench.drawerFrames[name] else { check(false, "\(Int(width)) pt, \(name): drawn"); continue }
                let wanted = name == "alexandria" ? SiloLayout.defaultReaderWidth : WorkbenchLayout.defaultPanelWidth
                print("    \(Int(width)) × \(Int(height)): \(name) \(Int(frame.width)) pt wide from x \(Int(frame.minX)) (wanted \(Int(wanted)))")
                check(roomLayout() == closed, "\(Int(width)) pt, \(name): the rooms keep \(Int(closed.width)) pt each")
                check(frame.minX >= 0 && frame.maxX <= host.bounds.width && frame.width >= 300 && frame.width <= wanted, "\(Int(width)) pt, \(name): the drawer fits the window (\(Int(frame.width)) pt)")
                if wanted > frame.width { check(frame.width < wanted, "\(Int(width)) pt, \(name): the drawer shrank instead of the chats") }
                if let close = closeFrame(name) { check(frame.contains(close) && host.bounds.contains(close), "\(Int(width)) pt, \(name): Close is visible") }
                else { check(false, "\(Int(width)) pt, \(name): Close drawn") }
                library.setDrawer(drawer, open: false); settle(host)
            }
            unmount(window)
        }

        // MARK: Width rule
        check(PanelDrawer.width(detailWidth: 2000, wanted: 600) == 600, "a wide window gives each drawer its own width")
        check(PanelDrawer.width(detailWidth: 900, wanted: 1060) == 900 - 66 - 14 - 48, "a narrow window shrinks the drawer, leaving a strip of the rooms")
        check(PanelDrawer.width(detailWidth: 500, wanted: 1060) == 380, "it never shrinks below 380 pt while the window has room for it")
        check(PanelDrawer.width(detailWidth: .nan, wanted: 600) == 0 && PanelDrawer.width(detailWidth: 2000, wanted: .infinity) == PanelDrawer.minimumWidth, "bad geometry falls back safely")

        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { print("\(failures) FAILED"); exit(1) }
        exit(0)
    }
}
