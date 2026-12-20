import AppKit
import SwiftUI
import Foundation

// Workbench Step 4, item 1: clicks in the drawer list open the card drawn under the pointer, and a
// dragged card lands on the card drawn under the pointer, in a short list, a scrolled list and
// after a card is moved. (Hover can't be driven offscreen: SwiftUI reads the real pointer.)
//
// The whole window (ConversationView, drawer column, rail) is hosted in an offscreen window that
// says it is the key window and reports a synthetic pointer, so keyboard focus and hover behave
// as they do in Jason's live window. Mouse events go through NSWindow.sendEvent and AppKit's
// own hit testing. Nothing is ever shown on screen.

/// Connects to nothing: no provider is contacted, nothing is ever sent.
@MainActor private final class ShotsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-workbench-clicks-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Click fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

/// The pointer this test process reports (screen coordinates). Only this test process reads it:
/// NSEvent.mouseLocation is redirected here so hover and scroll-wheel routing see the pointer
/// over the offscreen window instead of the real cursor.
enum TestPointer {
    nonisolated(unsafe) static var screen = NSPoint.zero
    nonisolated(unsafe) static var buttons = 0
    static func install() {
        for (name, test) in [(#selector(getter: NSEvent.mouseLocation), #selector(getter: NSEvent.silkwireTest_mouseLocation)),
                             (#selector(getter: NSEvent.pressedMouseButtons), #selector(getter: NSEvent.silkwireTest_pressedMouseButtons))] {
            guard let original = class_getClassMethod(NSEvent.self, name), let replacement = class_getClassMethod(NSEvent.self, test) else { continue }
            method_exchangeImplementations(original, replacement)
        }
    }
}
extension NSEvent {
    @objc class var silkwireTest_mouseLocation: NSPoint { TestPointer.screen }
    @objc class var silkwireTest_pressedMouseButtons: Int { TestPointer.buttons }
}

/// An offscreen window that behaves like the key window under a pointer the test places.
private final class KeyTestWindow: NSWindow {
    var pointer = NSPoint.zero
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
    func place(_ location: NSPoint) { pointer = location; TestPointer.screen = convertPoint(toScreen: location) }
}

@main struct WorkbenchClickTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        TestPointer.install()
        var failures = 0, passes = 0
        func check(_ ok: Bool, _ name: String) {
            if ok { passes += 1; print("PASS " + name) } else { failures += 1; print("FAIL " + name) }
        }
        let files = FileManager.default
        let root = SilkwireTemporary.directory.appendingPathComponent("WorkbenchClicks-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
        var room = Conversation(); room.projectID = project.id; room.title = "Collaboration"
        room.messages = [Message(author: "Jason", text: "Click test room.", state: "sent", createdAt: Date())]
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in ShotsTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        let defaults = SilkwireDefaults.store
        let deckKey = "silo.deck.v1", widthKey = "room.width.v1"
        let oldDeck = defaults.object(forKey: deckKey), oldWidth = defaults.object(forKey: widthKey)
        let oldTheme = defaults.object(forKey: ThemeChoice.storageKey)
        defer { defaults.set(oldDeck, forKey: deckKey); defaults.set(oldWidth, forKey: widthKey); defaults.set(oldTheme, forKey: ThemeChoice.storageKey) }
        defaults.set(SiloNavigator.encode(.init(openIDs: [room.id], focusedID: room.id)), forKey: deckKey)
        defaults.set(600.0, forKey: widthKey)
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)

        // Jason's live board shape: "Save says…" (his turn) dragged to the top, two High cards,
        // and "Team Settings…" with a blocker (a taller row).
        let file = FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project.id)
        func card(_ id: String, _ title: String, _ priority: FeaturePriority, owner: String? = "claude", blocker: String? = nil) -> FeatureItem {
            FeatureItem(id: id, title: title, description: "Synthetic card for the click test.", acceptanceCriteria: ["The click opens this card"],
                        status: .proposed, owner: owner, blocker: blocker ?? "", priority: priority, originRoomID: room.id)
        }
        func seed(extra: Int) throws {
            var items = [card("F000001", "Team Settings & New Session Button", .high, blocker: "Per vendor limitations."),
                         card("F000002", "Real model, effort and speed per teammate", .high),
                         card("F000003", "Message actions: icon toolbar on hover", .normal),
                         card("F000004", "Save says which field was rejected and why", .normal, owner: nil)]
            for index in 0..<extra { items.append(card(String(format: "F%06d", 5 + index), "Synthetic card \(index + 1) for scrolling", .normal)) }
            _ = try file.update { board in
                board.items = items; board.nextID = items.count + 1
                board.listOrder = ["F000004", "F000002", "F000001", "F000003"] + items.dropFirst(4).map(\.id)
                board.revision += 1
            }
        }
        try seed(extra: 0)

        let presenter = WorkbenchPresenter.shared
        presenter.refresh(store)
        AgentTestWorkbench.recording = true
        AlexandriaState.initialDrawer = .workbench
        defer { AlexandriaState.initialDrawer = nil }

        /// Runs the app's event loop for a while, dispatching queued events as NSApp.run does, and
        /// draws the open windows each turn as a live window does every frame (an offscreen window
        /// otherwise only draws when asked, and SwiftUI settles where things are when it draws).
        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is KeyTestWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }

        func run(_ label: String, height: CGFloat, width: CGFloat = 1400, body: (KeyTestWindow, NSHostingView<AnyView>) throws -> Void) throws {
            let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = KeyTestWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true
            window.contentView = host; window.acceptsMouseMovedEvents = true
            window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            // Release the window's views when the run ends, so they stop laying out (and reporting).
            defer { window.orderOut(nil); window.contentView = nil; window.close(); AgentTestWorkbench.rowFrames = [:]; AgentTestWorkbench.listFrame = nil }
            AgentTestWorkbench.roomWidth = 0; AgentTestWorkbench.roomArea = 0
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) }
            guard !NSApplication.shared.isActive, window.frame.maxX < 0 || window.frame.maxY < 0 else { throw nativeFailure("Click test window must stay off screen") }
            print("— \(label)")
            try body(window, host)
        }

        /// A SwiftUI (host, top-left) point to the window's own coordinates.
        func windowPoint(_ host: NSView, _ point: CGPoint) -> NSPoint { host.convert(point, to: nil) }

        func send(_ window: KeyTestWindow, _ type: NSEvent.EventType, _ location: NSPoint) {
            window.place(location)
            if type == .leftMouseDown { TestPointer.buttons = 1 } else if type == .leftMouseUp { TestPointer.buttons = 0 }
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                 clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0) else { return }
            // On the app's own queue, as hardware input arrives (a gesture may track the press there).
            NSApp.postEvent(event, atStart: false)
            pump(0.02)
        }
        /// The window as drawn, with the measured frame of one card and the click point marked.
        func capture(_ host: NSView, _ name: String, frame: CGRect, point: CGPoint) {
            guard let folder = ProcessInfo.processInfo.environment["SILKWIRE_WORKBENCH_CLICK_SHOTS"],
                  let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = NSImage(size: host.bounds.size); image.addRepresentation(bitmap)
            let marked = NSImage(size: host.bounds.size, flipped: true) { _ in
                image.draw(in: host.bounds)
                NSColor.red.setStroke(); let box = NSBezierPath(rect: frame); box.lineWidth = 2; box.stroke()
                NSColor.yellow.setFill(); NSBezierPath(ovalIn: CGRect(x: point.x - 5, y: point.y - 5, width: 10, height: 10)).fill()
                return true
            }
            guard let tiff = marked.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try? png.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
        func click(_ window: KeyTestWindow, _ host: NSView, _ point: CGPoint) {
            let location = windowPoint(host, point)
            send(window, .mouseMoved, location); pump(0.1)
            send(window, .leftMouseDown, location); pump(0.05)
            send(window, .leftMouseUp, location); pump(0.5)
        }
        func back() { presenter.openCard = nil; pump(0.6) }
        func visibleRows() -> [(String, CGRect)] {
            let list = AgentTestWorkbench.listFrame ?? .infinite
            return AgentTestWorkbench.rowFrames.filter { list.insetBy(dx: 0, dy: -0.5).contains($0.value) }.sorted { $0.value.minY < $1.value.minY }
        }
        func title(_ id: String?) -> String { presenter.board?.items.first { $0.id == id }?.title ?? "none" }

        func exercise(_ label: String, _ window: KeyTestWindow, _ host: NSView) {
            // Jason's repro: open "Save says…", go Back, then click each row.
            if let save = visibleRows().first(where: { $0.0 == "F000004" })?.1 {
                click(window, host, CGPoint(x: save.midX, y: save.midY))
                check(presenter.openCard == "F000004", "\(label): clicking “Save says…” opens it")
                back()
            } else {
                // Scrolled past it: open and close it the way the keyboard does.
                presenter.openCard = "F000004"; pump(0.5); back()
            }
            print("  list focused after Back: \(AgentTestWorkbench.listFocused) · highlighted \(presenter.returnFocus ?? "none") · events \(AgentTestWorkbench.events)")
            let rows = visibleRows()
            check(rows.count >= 4, "\(label): \(rows.count) rows are fully visible")
            // Dragging the last visible card: letting go anywhere over another card (top, middle,
            // bottom, or the gap under it) lands on that card, measured from the drawn rows.
            if let board = presenter.board, let source = rows.last?.0, let group = board.drawerGroup(of: source)?.map(\.id) {
                let geometry = WorkbenchListGeometry(frames: AgentTestWorkbench.rowFrames)
                for (id, frame) in rows where id != source {
                    let spots = [frame.minY + 1, frame.midY, frame.maxY - 1, frame.maxY + 2.5]
                    let landed = spots.map { geometry.dropTarget(for: source, in: group, at: CGPoint(x: frame.midX, y: $0)) }
                    check(landed.allSatisfy { $0 == id }, "\(label): dropping “\(title(source))” over “\(title(id))” lands on it (\(landed.map { title($0) }))")
                    check(geometry.card(at: CGPoint(x: frame.midX, y: frame.midY), among: group) == id, "\(label): the card drawn at the middle of “\(title(id))” is that card")
                }
            }
            for (id, _) in rows {
                for part in ["top", "middle", "bottom"] {
                    // Where the card is drawn now (Back rebuilds the list), and it must be fully in view.
                    guard let frame = visibleRows().first(where: { $0.0 == id })?.1 else {
                        check(false, "\(label): “\(title(id))” is in view before clicking its \(part)"); continue
                    }
                    let y = part == "top" ? frame.minY + 4 : part == "middle" ? frame.midY : frame.maxY - 4
                    capture(host, "\(label)-\(id)-\(part)".replacingOccurrences(of: " ", with: "-"), frame: frame, point: CGPoint(x: frame.midX, y: y))
                    AgentTestWorkbench.events = []
                    click(window, host, CGPoint(x: frame.midX, y: y))
                    check(presenter.openCard == id && presenter.returnFocus == id,
                          "\(label): clicking the \(part) of “\(title(id))” opens it (opened: \(title(presenter.openCard)), highlighted: \(title(presenter.returnFocus)), events: \(AgentTestWorkbench.events))")
                    back()
                    // Back from that card: the highlight returns to it, not a neighbour.
                    check(presenter.returnFocus == id, "\(label): after Back the highlight is on “\(title(id))” (it’s on \(title(presenter.returnFocus)))")
                }
            }
        }

        AlexandriaState.initialDrawer = nil
        try run("search by exact title", height: 900) { window, host in
            @MainActor func searchField(_ view: NSView) -> NSTextField? {
                if let field = view as? NSTextField, field.placeholderString?.contains("and Forge") == true { return field }
                return view.subviews.lazy.compactMap(searchField).first
            }
            guard let field = searchField(host) else { check(false, "the site search field is present"); return }
            let frame = field.convert(field.bounds, to: host)
            click(window, host, CGPoint(x: frame.midX, y: frame.midY))
            guard let editor = field.currentEditor() as? NSTextView else { check(false, "the search field has the keyboard"); return }
            let title = "Team Settings & New Session Button"
            editor.insertText(title, replacementRange: NSRange(location: 0, length: 0))
            pump(0.4)
            guard let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) else { return }
            window.sendEvent(enter); pump(0.7)
            check(presenter.openCard == "F000001" && AgentTestWorkbench.library?.featuresOpen == true,
                  "entering the exact title in site search opens its Workbench card: " + title)
        }
        presenter.openCard = nil
        AlexandriaState.initialDrawer = .workbench

        try run("short list", height: 900) { window, host in exercise("short list", window, host) }

        try seed(extra: 14); presenter.refresh(store)
        try run("scrolled list", height: 700) { window, host in
            // Scroll the drawer list's own scroll view (synthetic wheel events don't reach SwiftUI offscreen).
            if let row = AgentTestWorkbench.rowFrames["F000002"] {
                var view = window.contentView?.superview?.hitTest(windowPoint(host, CGPoint(x: row.midX, y: row.midY)))
                while let current = view, !(current is NSScrollView) { view = current.superview }
                if let scroll = view as? NSScrollView {
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: 420)); scroll.reflectScrolledClipView(scroll.contentView)
                }
                pump(0.6)
                let moved = (AgentTestWorkbench.rowFrames["F000002"]?.minY ?? row.minY) - row.minY
                print("  list scrolled by \(moved) pt")
                check(moved < -300, "scrolled list: the drawer list is scrolled down \(Int(-moved)) pt")
            }
            exercise("scrolled list", window, host)
        }

        try seed(extra: 0); presenter.refresh(store)
        try run("after a move", height: 900) { window, host in
            // SwiftUI gestures ignore synthetic mouse events offscreen, so the drag itself can't be
            // driven here. This makes the same move the drag's release makes: "Message actions…"
            // (last) let go over "Save says…" (first), using the drop target measured from the rows.
            guard let projectID = store.conversation.projectID, let service = store.featuresService(project: projectID, room: store.conversation.id),
                  let board = presenter.board, let to = AgentTestWorkbench.rowFrames["F000004"], let group = board.drawerGroup(of: "F000003")?.map(\.id),
                  let target = WorkbenchListGeometry(frames: AgentTestWorkbench.rowFrames).dropTarget(for: "F000003", in: group, at: CGPoint(x: to.midX, y: to.minY + 10)) else {
                check(false, "after a move: board and rows available"); return
            }
            check(target == "F000004", "after a move: letting go over “Save says…” targets it")
            presenter.board = try? service.reorder("F000003", onto: target, expected: board.revision, roomID: store.conversation.id)
            pump(0.8)
            let saved = try? file.read()
            // Every card here is a finished Proposed brief, so Jason is up on all four ("Set it Ready",
            // Workbench roomy): the moved card takes "Save says…"'s place at the top.
            check(saved?.drawerGroups.active.map(\.id) == ["F000003", "F000004", "F000002", "F000001"], "after a move: the new order is saved (\(saved?.drawerGroups.active.map(\.id) ?? []))")
            let drawn = AgentTestWorkbench.rowFrames.sorted { $0.value.minY < $1.value.minY }.map(\.key)
            check(drawn == saved?.drawerGroups.active.map(\.id), "after a move: the rows are drawn in the new order (\(drawn))")
            exercise("after a move", window, host)
        }

        // The saved order survives closing and reopening the drawer.
        let reopened = try file.read().drawerGroups.active.map(\.id)
        try run("reopened", height: 900) { _, _ in
            check(presenter.board?.drawerGroups.active.map(\.id) == reopened && AgentTestWorkbench.rowFrames.sorted { $0.value.minY < $1.value.minY }.map(\.key) == reopened,
                  "reopened: the list shows the dragged order (\(reopened))")
        }

        // MARK: Item 2: Workbench keeps Jason's room width (Medium, Narrow, Wide), as Alexandria and Future do.
        try seed(extra: 0); presenter.refresh(store)
        for (name, preferred) in [("Narrow", 520.0), ("Medium", 600.0), ("Wide", 740.0)] {
            defaults.set(preferred, forKey: widthKey)
            var closed: CGFloat = 0, open: CGFloat = 0
            AlexandriaState.initialDrawer = nil
            try run("\(name) room, drawer closed", height: 900, width: 1500) { _, _ in closed = AgentTestWorkbench.roomWidth; print("  room area \(AgentTestWorkbench.roomArea) · columns \(AgentTestWorkbench.roomColumns)") }
            AlexandriaState.initialDrawer = .workbench
            try run("\(name) room, drawer open", height: 900, width: 1500) { _, _ in open = AgentTestWorkbench.roomWidth; print("  room area \(AgentTestWorkbench.roomArea) · columns \(AgentTestWorkbench.roomColumns)") }
            check(closed == CGFloat(preferred) && open == CGFloat(preferred),
                  "\(name) room: \(Int(closed)) pt with Workbench closed, \(Int(open)) pt with it open (chosen \(Int(preferred)))")
        }
        defaults.set(600.0, forKey: widthKey)
        // The panel math: Workbench opens over the rooms at Jason's width, kept inside the window
        // with some room still showing to its left; the rooms are never part of it.
        // Panels 1 (Nov 24): the drawer floats 14 pt off the rail (Future's style), so narrow windows
        // give it 14 pt less than the old flush panel (586 → 572; 386 → its 380 floor).
        for (detail, preferred, expected) in [(1400.0, 600.0, 600.0), (1100.0, 600.0, 600.0), (900.0, 600.0, 600.0), (700.0, 600.0, 572.0),
                                              (1400.0, 200.0, 380.0), (1400.0, 2000.0, 1100.0), (500.0, 600.0, 380.0)] as [(CGFloat, CGFloat, CGFloat)] {
            let width = WorkbenchLayout.panelWidth(detailWidth: detail, preferred: preferred)
            check(width == expected, "a \(Int(detail))-pt room area with \(Int(preferred)) pt chosen: a \(Int(width))-pt Workbench panel over the rooms (expected \(Int(expected)))")
        }

        print(failures == 0 ? "PASS: \(passes) Workbench click checks" : "FAIL: \(failures) of \(passes + failures) Workbench click checks")
        exit(failures == 0 ? 0 : 1)
    }
}
