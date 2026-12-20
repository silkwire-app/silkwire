import AppKit
import SwiftUI
import Foundation

// Beta 16, part B, item 6: side panels.
// 1. Alexandria's first view (its library) opens as wide as Future and Forge; a document opens
//    wider; going back returns to the library's narrower width.
// 2. Every drawer's resize handle drags with a real mouse: Alexandria (library and page), Future,
//    Forge and Folio. Each drag is real AppKit mouse events (leftMouseDown, leftMouseDragged…,
//    leftMouseUp) posted to the window at the handle and delivered by the window's own hit
//    testing. No drag handler is called directly and no width is set directly.
// Ariadne shares the same handle but runs WebKit, which the test runner doesn't allow; it isn't
// dragged here.
// The real window (ConversationView) is drawn offscreen with synthetic rooms; no provider is
// contacted, nothing is sent and no real library is opened.

@MainActor private final class RealDragTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-real-drag-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Drag fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class RealDragWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct PanelsRealDragTests {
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
        guard let configuredTemp = ProcessInfo.processInfo.environment["TMPDIR"] else { throw nativeFailure("Run through Scripts/test.swift") }
        let root = try NativeTemporaryDirectory.canonical(URL(fileURLWithPath: configuredTemp)).appendingPathComponent("PanelsRealDrag-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_BETA16_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try files.createDirectory(at: shots, withIntermediateDirectories: true) }

        // MARK: Fixture: a Project with a team room, a page to read and two Forge cards
        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"
        team.messages = [Message(author: "Jason", text: "Panels drag with the mouse.", state: "sent")]
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in RealDragTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        let futureBody = try FutureMarkdown.encode(FuturePage(preamble: "# Future\n\n## North Stars\n\n- Panels drag with the mouse\n",
                                                               items: [FutureItem(title: "Every drawer resizes", details: "Alexandria, Future, Forge and Folio.")]))
        store.saveLibraryPage(id: UUID(), section: LibrarySection.shared.rawValue, title: "Future", body: futureBody, baseRevision: nil)
        let guideID = UUID()
        store.saveLibraryPage(id: guideID, section: LibrarySection.shared.rawValue, title: "How the team works",
                              body: "# How the team works\n\n## Rooms\n\nEach teammate has a room.\n\n## Handoffs\n\nBuilders hand off a bundle.", baseRevision: nil)
        let file = FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project.id)
        _ = try file.update { board in
            board.items = [FeatureItem(id: "F000001", title: "Panels drag", description: "Every drawer's handle drags.",
                                       acceptanceCriteria: ["A real mouse moves it"], status: .building, owner: "claude", priority: .high, originRoomID: team.id)]
            board.nextID = 2
        }
        WorkbenchPresenter.shared.refresh(store)

        // Fresh widths: nothing saved for any drawer, as on a fresh library.
        let defaults = SilkwireDefaults.store
        let widthKeys = ["workbench": WorkbenchLayout.widthKey, "future": PanelWidths.futureKey, "alexandria.library": PanelWidths.alexandriaLibraryKey,
                         "alexandria.page": PanelWidths.alexandriaPageKey, "folio": "folio.panelWidth.v1"]
        let keys = ["silo.deck.v1", "room.width.v1", "silo.width", "alexandria.mode", "alexandria.placement", "alexandria.drafts", "alexandria.readerWidth", ThemeChoice.storageKey] + Array(widthKeys.values)
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        for key in keys { defaults.removeObject(forKey: key) }
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        AgentTestWorkbench.recording = true

        // MARK: Window helpers
        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is RealDragWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func settle(_ host: NSView) { for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) } }
        AlexandriaState.initialDrawer = nil
        AgentTestWorkbench.drawerFrames = [:]
        let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(x: 0, y: 0, width: 2300, height: 1100)
        let window = RealDragWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderFront(nil) // parked off every screen by AgentTestOffscreen
        settle(host)
        guard !NSApplication.shared.isActive, window.frame.maxX < 0 || window.frame.maxY < 0, let library = AgentTestWorkbench.library else {
            throw nativeFailure("window not mounted offscreen")
        }
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func save(_ name: String) {
            guard let shots, let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent(name + ".png"))
        }

        func drawerName(_ view: String) -> String { view.hasPrefix("alexandria") ? "alexandria" : view }
        func open(_ view: String) {
            AgentTestWorkbench.drawerFrames[drawerName(view)] = nil
            switch view {
            case "alexandria.page": library.show(page: guideID)
            case "alexandria.library": library.setDrawer(.alexandria, open: true); if library.reading { library.go(.section(.shared)) }
            case "future": library.setDrawer(.future, open: true)
            case "workbench": library.setDrawer(.workbench, open: true)
            default: library.setDrawer(.folio, open: true)
            }
            settle(host)
        }
        func close(_ view: String) {
            let drawer: AlexandriaState.Drawer = view.hasPrefix("alexandria") ? .alexandria : view == "future" ? .future : view == "workbench" ? .workbench : .folio
            library.setDrawer(drawer, open: false); settle(host)
        }
        func drawn(_ view: String) -> CGFloat { AgentTestWorkbench.drawerFrames[drawerName(view)]?.width ?? 0 }

        // MARK: 1. Alexandria's widths: library = Future = Forge; a document wider; back narrower
        var widths: [String: CGFloat] = [:]
        for view in ["future", "workbench", "alexandria.library"] { open(view); widths[view] = drawn(view); close(view) }
        print("    fresh widths: future \(Int(widths["future"]!)), forge \(Int(widths["workbench"]!)), alexandria library \(Int(widths["alexandria.library"]!))")
        check(widths["future"]! > 0 && abs(widths["future"]! - widths["workbench"]!) < 1, "Future and Forge open at the same width (\(Int(widths["future"]!)) pt)")
        check(abs(widths["alexandria.library"]! - widths["future"]!) < 1,
              "Alexandria's first view (its library) opens as wide as Future and Forge (\(Int(widths["alexandria.library"]!)) pt vs \(Int(widths["future"]!)) pt)")
        open("alexandria.library")
        let libraryFirst = drawn("alexandria.library")
        check(!library.reading, "Alexandria opens on its library, not a page")
        save("alexandria-library-midnight")
        library.show(page: guideID); settle(host)
        let page = drawn("alexandria.page")
        check(library.reading && page > libraryFirst + 100, "a document opens wider (\(Int(page)) pt, library \(Int(libraryFirst)) pt)")
        save("alexandria-document-midnight")
        library.go(.section(.shared)); settle(host)
        let back = drawn("alexandria.library")
        check(!library.reading && abs(back - libraryFirst) < 1, "going back returns to the narrow width (\(Int(back)) pt)")
        close("alexandria.library")

        // MARK: 2. A real mouse drag on each drawer's handle
        /// A mouse event at a point in SwiftUI's global space (top-left origin, the hosting view's).
        func post(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) {
            let point = host.convert(NSPoint(x: x, y: host.isFlipped ? y : host.bounds.height - y), to: nil)
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                 pressure: type == .leftMouseUp ? 0 : 1) else { return }
            NSApp.postEvent(event, atStart: false)
            pump(0.06)
        }
        /// Presses on the handle (the drawer's left edge, halfway down), moves `by` points in steps,
        /// and lets go. Negative is left, which widens the drawer.
        func drag(_ view: String, by distance: CGFloat) -> Bool {
            guard let frame = AgentTestWorkbench.drawerFrames[drawerName(view)] else { return false }
            let x = frame.minX, y = frame.midY
            post(.leftMouseDown, x: x, y: y)
            for step in 1...8 { post(.leftMouseDragged, x: x + distance * CGFloat(step) / 8, y: y) }
            post(.leftMouseUp, x: x + distance, y: y)
            settle(host)
            return true
        }
        let windowFrame = window.frame
        let openRoom = store.conversation.id
        for view in ["alexandria.library", "alexandria.page", "future", "workbench", "folio"] {
            open(view)
            let before = drawn(view)
            let savedBefore = defaults.object(forKey: widthKeys[view]!) as? Double
            guard before > 0, drag(view, by: -180) else { check(false, "\(view) is open with a handle on its left edge"); close(view); continue }
            let wider = drawn(view)
            let savedWider = defaults.double(forKey: widthKeys[view]!)
            print("    \(view): \(Int(before)) pt → dragged left 180 → \(Int(wider)) pt, saved \(Int(savedWider)) (was \(savedBefore.map { String(Int($0)) } ?? "nothing"))")
            check(abs(wider - (before + 180)) < 2, "\(view): a real mouse drag left on its handle widens it by 180 pt (\(Int(before)) → \(Int(wider)) pt)")
            check(abs(savedWider - Double(before + 180)) < 2, "\(view): the dragged width is remembered (\(Int(savedWider)) pt)")
            _ = drag(view, by: 120)
            let narrower = drawn(view)
            check(abs(narrower - (wider - 120)) < 2, "\(view): dragging right narrows it again (\(Int(wider)) → \(Int(narrower)) pt)")
            if view == "folio" { save("folio-dragged-midnight") }
            close(view)
        }
        check(window.frame == windowFrame, "dragging a handle never moves the window")
        check(store.conversation.id == openRoom, "dragging a handle never switches rooms")

        // Each drawer keeps its own width: reopening shows the width it was dragged to.
        for view in ["future", "workbench", "folio"] {
            open(view)
            let shown = drawn(view), saved = defaults.double(forKey: widthKeys[view]!)
            check(abs(shown - CGFloat(saved)) < 1, "\(view) reopens at its own dragged width (\(Int(shown)) pt)")
            close(view)
        }

        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { print("SUITE FAIL: PanelsRealDragTests"); exit(1) }
        print("SUITE PASS: PanelsRealDragTests")
    }
}
