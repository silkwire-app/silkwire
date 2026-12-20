import AppKit
import SwiftUI
import Foundation

// Panels round 3 (Nov 24): Esc must work for real. Jason's live finding on 6008c72: Esc didn't close
// a drawer that was simply open (right after opening it from the rail, or after clicking its body),
// nor Future from an expanded card, while it did close Future after typing in "Add to Future…" and
// Workbench from inside an open card. PanelsEscTests (round 2) cleared the keyboard focus before
// every Esc and opened drawers in code, so it never met the case Jason meets.
// Every case here starts from Jason's real sequence, with real events on the app's own queue: click
// into the chat draft and type, click the drawer's button in the right sidebar, do the case, press
// Esc. Each case logs which control had the keyboard and which handler closed the drawer (or why
// none did), then checks the drawer closed, the draft text and cursor stayed, and the next typed
// character lands in the draft. Two windows, each with its draft and drawer, come last.
// Synthetic room only; no provider is contacted, nothing is sent, Jason's library is never opened.
// This file runs unchanged on 6008c72 (where the broken cases fail) and on the fix.


@MainActor private final class PanelsEscRealTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-panels-esc-real-tests-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Panels fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

/// The pointer as AppKit reports it, placed by the test (offscreen windows have no real pointer).
enum EscPointer {
    nonisolated(unsafe) static var screen = NSPoint.zero
    nonisolated(unsafe) static var buttons = 0
    static func install() {
        for (name, test) in [(#selector(getter: NSEvent.mouseLocation), #selector(getter: NSEvent.panelsEscReal_mouseLocation)),
                             (#selector(getter: NSEvent.pressedMouseButtons), #selector(getter: NSEvent.panelsEscReal_pressedMouseButtons))] {
            guard let original = class_getClassMethod(NSEvent.self, name), let replacement = class_getClassMethod(NSEvent.self, test) else { continue }
            method_exchangeImplementations(original, replacement)
        }
    }
}
extension NSEvent {
    @objc class var panelsEscReal_mouseLocation: NSPoint { EscPointer.screen }
    @objc class var panelsEscReal_pressedMouseButtons: Int { EscPointer.buttons }
}

/// An offscreen window that behaves like the key window under a pointer the test places.
private final class PanelsEscRealWindow: NSWindow {
    var pointer = NSPoint.zero
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
    func place(_ location: NSPoint) { pointer = location; EscPointer.screen = convertPoint(toScreen: location) }
}

@main struct PanelsEscRealTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        EscPointer.install()
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("PanelsEscReal-" + UUID().uuidString)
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
        let store = ConversationStore(directory: root, transportFactory: { _, _ in PanelsEscRealTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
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
                for window in NSApp.windows where window is PanelsEscRealWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func settle(_ host: NSView) { for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) } }
        func mount(width: CGFloat, height: CGFloat) -> (PanelsEscRealWindow, NSHostingView<AnyView>, AlexandriaState)? {
            AlexandriaState.initialDrawer = nil
            AgentTestWorkbench.drawerFrames = [:]
            let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
            host.appearance = NSAppearance(named: .darkAqua)
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = PanelsEscRealWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            settle(host)
            guard !NSApplication.shared.isActive, window.frame.maxX < 0 || window.frame.maxY < 0, let library = AgentTestWorkbench.library else { return nil }
            return (window, host, library)
        }
        func unmount(_ window: NSWindow) { window.orderOut(nil); window.contentView = nil; window.close(); pump(0.3) }

        // Keys and clicks go on the app's own event queue, as hardware input arrives, and reach the
        // app through its normal dispatch (key monitors, key equivalents, the responder chain).
        func key(_ characters: String, keyCode: UInt16, flags: NSEvent.ModifierFlags = [], in window: NSWindow, wait: Double = 0.05) {
            makeKey(window)
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil, characters: characters,
                                                   charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode) else { continue }
                NSApp.postEvent(event, atStart: false)
            }
            pump(wait)
        }
        /// AppKit sends keys to its key window, whatever window an event names, so the window being
        /// typed in becomes the key window first, as a click in it does for Jason.
        func makeKey(_ window: NSWindow) {
            if NSApp.keyWindow !== window { window.makeKey(); pump(0.05) }
        }
        func typeText(_ text: String, in window: NSWindow) { for character in text { key(String(character), keyCode: 0, in: window) }; pump(0.3) }
        func esc(_ window: NSWindow) { key("\u{1b}", keyCode: 53, in: window, wait: 0.9) }
        func left(_ window: NSWindow) { key(String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!)), keyCode: 123, flags: [.numericPad, .function], in: window) }
        func mouse(_ window: PanelsEscRealWindow, _ type: NSEvent.EventType, _ location: NSPoint) {
            window.place(location)
            if type == .leftMouseDown { EscPointer.buttons = 1 } else if type == .leftMouseUp { EscPointer.buttons = 0 }
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                 clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0) else { return }
            NSApp.postEvent(event, atStart: false)
            pump(0.02)
        }
        /// A real click at a point in the window's own (bottom-left) coordinates.
        func click(_ window: PanelsEscRealWindow, at location: NSPoint) {
            mouse(window, .mouseMoved, location); pump(0.1)
            mouse(window, .leftMouseDown, location); pump(0.05)
            mouse(window, .leftMouseUp, location); pump(0.6)
        }
        /// A real click at a point in SwiftUI's global (top-left) space for this window's content.
        func click(_ window: PanelsEscRealWindow, _ host: NSView, _ point: CGPoint) { click(window, at: host.convert(point, to: nil)) }

        // Offscreen, SwiftUI builds its accessibility tree only once an assistive client is
        // present; the test says one is, then finds controls by the labels VoiceOver reads.
        for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) }
        func axLabel(_ node: NSObject) -> String? { node.responds(to: NSSelectorFromString("accessibilityLabel")) ? node.value(forKey: "accessibilityLabel") as? String : nil }
        func axChildren(_ node: NSObject) -> [NSObject] { node.responds(to: NSSelectorFromString("accessibilityChildren")) ? (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : [] }
        func axFrame(_ node: NSObject) -> NSRect { node.responds(to: NSSelectorFromString("accessibilityFrame")) ? (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero : .zero }
        /// A control found by its accessibility label, with its frame in the window's coordinates.
        func control(_ label: (String) -> Bool, in window: NSWindow) -> NSRect? {
            func search(_ node: NSObject, depth: Int) -> NSRect? {
                guard depth < 80 else { return nil }
                if let name = axLabel(node), label(name) {
                    let screen = axFrame(node)
                    if screen.width > 0, screen.height > 0 { return window.convertFromScreen(screen) }
                }
                for child in axChildren(node) { if let found = search(child, depth: depth + 1) { return found } }
                return nil
            }
            return window.contentView.flatMap { search($0, depth: 0) }
        }
        /// Clicks the control whose label is, or starts with, `labelText` (rows and pages add details
        /// after a comma). The Workbench rail button only takes clicks on its drawn icon and name, so
        /// it's clicked on its name.
        /// A control's accessibility value (a Future card reads "Expanded" or "Collapsed").
        func cardValue(_ labelText: String, in window: NSWindow) -> String? {
            func search(_ node: NSObject, depth: Int) -> String? {
                guard depth < 80 else { return nil }
                if axLabel(node) == labelText, node.responds(to: NSSelectorFromString("accessibilityValue")) { return node.value(forKey: "accessibilityValue") as? String }
                for child in axChildren(node) { if let found = search(child, depth: depth + 1) { return found } }
                return nil
            }
            return window.contentView.flatMap { search($0, depth: 0) }
        }
        func press(_ labelText: String, in window: PanelsEscRealWindow) -> Bool {
            guard let frame = control({ $0 == labelText }, in: window) ?? control({ $0.hasPrefix(labelText + ",") }, in: window) else {
                print("    (no control labelled “\(labelText)” in the window)"); return false
            }
            let point = labelText.hasSuffix("Forge") ? NSPoint(x: frame.midX, y: frame.minY + 5) : NSPoint(x: frame.midX, y: frame.midY)
            click(window, at: point); return true
        }
        func textField(_ placeholder: String, in window: NSWindow) -> NSRect? {
            func find(_ view: NSView) -> NSTextField? {
                if let field = view as? NSTextField, field.placeholderString == placeholder { return field }
                for child in view.subviews { if let found = find(child) { return found } }
                return nil
            }
            return window.contentView.flatMap(find).map { $0.convert($0.bounds, to: nil) }
        }
        func composer(_ window: NSWindow) -> AttachmentTextView? { ComposerFocus.field(for: team.id, in: window) }
        func clickComposer(_ window: PanelsEscRealWindow) {
            guard let field = composer(window) else { print("    (no composer in the window)"); return }
            let frame = field.convert(field.visibleRect, to: nil)
            click(window, at: NSPoint(x: frame.maxX - 12, y: frame.midY))
            if window.firstResponder !== field {
                // An offscreen test app is never active, and AppKit doesn't pass a first click to a
                // text view in an inactive app, so the click itself may not move the keyboard.
                print("    (the click didn't move the keyboard into the draft; placing it there)")
                window.makeFirstResponder(field); pump(0.1)
            }
            // A click lands the cursor where it falls; the end of the draft is where typing goes.
            key(String(Character(UnicodeScalar(NSDownArrowFunctionKey)!)), keyCode: 125, flags: [.numericPad, .function, .command], in: window)
        }
        /// The keyboard's holder: a composer (which room), a field in a drawer, or another view.
        func focus(_ window: NSWindow) -> String {
            guard let responder = window.firstResponder else { return "nothing" }
            if let room = ComposerFocus.room(of: responder as? NSView) { return room == team.id ? "the chat draft (Collaboration's composer)" : "another room's composer" }
            if let text = responder as? NSTextView, text.isFieldEditor { return "a text field (field editor\(text.isEditable ? ", editable" : ""))" }
            if let text = responder as? NSTextView { return "a text view (\(type(of: text)), \(text.isEditable ? "editable" : "read-only"))" }
            if responder === window { return "the window itself (no view)" }
            return String(describing: type(of: responder))
        }
        func responderChain(_ window: NSWindow) -> String {
            var names: [String] = [], next = window.firstResponder
            while let responder = next, names.count < 12 { names.append(String(describing: type(of: responder)).prefix(48).description); next = responder.nextResponder }
            return names.joined(separator: " → ")
        }
        func drawerName(_ drawer: AlexandriaState.Drawer?) -> String {
            switch drawer { case .future: return "Future"; case .workbench: return "Workbench"; case .alexandria: return "Alexandria"; case .ariadne: return "Ariadne"; case nil: return "none" }
        }

        // MARK: One case: Jason's sequence, then Esc, then a typed character
        struct Outcome { var closed: Bool; var focus: String; var handler: String }
        func runCase(_ name: String, drawer: AlexandriaState.Drawer, rail: String, window: PanelsEscRealWindow, host: NSView, library: AlexandriaState,
                     draftStart: String, otherWindow: (NSWindow, AlexandriaState)? = nil, step: (() -> Void)?) -> Outcome {
            print("  — \(name)")
            // Jason's sequence: type a draft, click the drawer's button in the right sidebar, do the case.
            if library.drawer != nil { library.setDrawer(library.drawer!, open: false); settle(host) }
            clickComposer(window)
            typeText(draftStart, in: window)
            let opened = press(rail, in: window)
            settle(host)
            check(opened && library.drawer == drawer, "\(name): the rail's \(drawerName(drawer)) button opens the drawer")
            step?()
            settle(host)
            let holder = focus(window)
            let field = composer(window)
            let draftBefore = field?.string ?? "", cursorBefore = field?.selectedRange()
            let draftHadKeyboard = field != nil && window.firstResponder === field
            // Which handler acts: the shared shortcut logs its key; the composer's own Esc action is
            // watched by wrapping it for this one key.
            var composerEsc = false
            if let field, let own = field.escape { field.escape = { composerEsc = true; own() } }
            let otherBefore = otherWindow.map { $0.1.drawer }
            AgentTestWorkbench.events.removeAll()
            print("    keyboard on: \(holder)")
            print("    responder chain: \(responderChain(window))")
            esc(window)
            let closed = library.drawer == nil
            let shared = AgentTestWorkbench.events.filter { $0.hasPrefix("key esc") }
            var handler: String
            if !shared.isEmpty { handler = "the shared Esc shortcut (\(shared.joined(separator: ", ")))" }
            else if composerEsc { handler = "the chat draft's own Esc action (store.escapePressed: arms Stop, and does nothing with no reply running); the shared shortcut stood aside because the keyboard was in an editable text view" }
            else if closed { handler = "a local handler inside the drawer (Esc travelled up the responder chain as cancelOperation; the shared shortcut stood aside because the keyboard was in an editable text view)" }
            else { handler = "none" + (holder.contains("editable") || holder.contains("draft") ? " (the shared shortcut stood aside because the keyboard was in an editable text view)" : "") }
            print("    Esc → drawer \(closed ? "closed" : "still open (\(drawerName(library.drawer)))"); handled by \(handler)")
            check(closed, "\(name): Esc closes \(drawerName(drawer))")
            if let (other, otherLibrary) = otherWindow {
                check(otherLibrary.drawer == otherBefore, "\(name): the other window's drawer stays as it was (\(drawerName(otherLibrary.drawer)))")
                _ = other
            }
            if !closed { library.setDrawer(drawer, open: false); settle(host) }
            pump(0.5)
            let after = composer(window)
            check(after?.string == draftBefore, "\(name): the draft text is unchanged")
            if draftHadKeyboard, let cursorBefore {
                check(window.firstResponder === after && after?.selectedRange() == cursorBefore, "\(name): the cursor is still in the draft where it was")
            }
            check(window.firstResponder === after, "\(name): after Esc the keyboard is in the chat draft")
            let cursor = after?.selectedRange().location ?? 0
            typeText("Z", in: window)
            var expected = draftBefore
            expected.insert("Z", at: expected.index(expected.startIndex, offsetBy: min(cursor, expected.count)))
            check(composer(window)?.string == expected, "\(name): the next typed character lands in the draft")
            return Outcome(closed: closed, focus: holder, handler: handler)
        }

        // MARK: Each case runs in its own test process
        // On 6008c72 an Esc that reaches the chat draft throws inside AppKit (the composer's
        // cancelOperation calls an NSTextView method that doesn't exist). The app's own run loop logs
        // that and carries on, so Jason sees nothing happen; this harness pumps events itself, so the
        // process stops there. Running each case in its own child process keeps one case's stop from
        // hiding the others.
        let names = ["Future, freshly opened", "Future, after clicking its body", "Future, after typing in Add to Future…", "Future, from an expanded card",
                     "Future, after clicking back into the draft", "Workbench, freshly opened", "Workbench, after clicking its body", "Workbench, inside an open card",
                     "Workbench, inside an open card after clicking its body", "Workbench, after clicking back into the draft", "Alexandria, freshly opened",
                     "Alexandria, after clicking its body", "Alexandria, on a page", "Alexandria, after clicking back into the draft", "Two windows"]
        let environment = ProcessInfo.processInfo.environment
        guard let only = environment["SILKWIRE_ESC_CASE"] ?? (environment["SILKWIRE_ESC_AXDUMP"] != nil ? names[0] : nil) else {
            var summary: [String] = []
            for name in names {
                print("\n== \(name)")
                let child = Process()
                child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
                child.environment = environment.merging(["SILKWIRE_ESC_CASE": name]) { $1 }
                let pipe = Pipe(); child.standardOutput = pipe; child.standardError = pipe
                try child.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                child.waitUntilExit()
                let output = String(decoding: data, as: UTF8.self)
                var sawEsc = false
                for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
                    if line.hasPrefix("PASS ") { checks += 1; print(line) }
                    else if line.hasPrefix("FAIL: ") { checks += 1; failures += 1; print(line) }
                    else if line.hasPrefix("SUMMARY ") { summary.append(String(line.dropFirst(8))); print("    " + line.dropFirst(8)) }
                    else if line.hasPrefix("    ") || line.hasPrefix("  — ") { print(line); if line.contains("keyboard on:") { sawEsc = true } }
                    else if line.contains("Terminating app due to uncaught exception") { print("    " + line) }
                }
                let crashed = child.terminationReason == .uncaughtSignal || child.terminationStatus == 134
                if crashed {
                    checks += 1; failures += 1
                    let note = "\(name): Esc reached the chat draft, whose Esc threw “unrecognized selector cancelOperation:”, so nothing closed the drawer (the app logs this and carries on; this test process stops)"
                    print("FAIL: " + note)
                    summary.append("\(name): NOT closed. Esc went to the chat draft's AttachmentTextView.cancelOperation, which threw (no Esc action, super has no cancelOperation)\(sawEsc ? "" : " before the case could finish")")
                } else if child.terminationStatus != 0 && !output.contains("FAIL: ") {
                    checks += 1; failures += 1; print("FAIL: \(name): the case's process ended with exit \(child.terminationStatus)")
                }
            }
            print("\nWhat had the keyboard, and what Esc did:")
            for line in summary { print("  " + line) }
            print("\(checks - failures)/\(checks) checks passed")
            if failures > 0 { print("\(failures) FAILED"); exit(1) }
            exit(0)
        }

        // MARK: 1. One window, each of Jason's cases
        struct EscCase { let name: String; let drawer: AlexandriaState.Drawer; let rail: String; let draft: String; let step: (() -> Void)? }
        if only != "Two windows" {
            defaults.set(600.0, forKey: "room.width.v1"); defaults.set(600.0, forKey: "silo.width")
            defaults.set(SiloNavigator.encode(.init(openIDs: [team.id], focusedID: team.id)), forKey: "silo.deck.v1")
            guard let (window, host, library) = mount(width: 2300, height: 1100) else { throw nativeFailure("window not mounted") }
            if ProcessInfo.processInfo.environment["SILKWIRE_ESC_AXDUMP"] != nil {
                func dump(_ node: NSObject, _ depth: Int) {
                    guard depth < 40 else { return }
                    if let name = axLabel(node), !name.isEmpty { print(String(repeating: " ", count: depth) + "label=\(name) frame=\(axFrame(node))") }
                    for kid in axChildren(node) { dump(kid, depth + 1) }
                }
                let which = ProcessInfo.processInfo.environment["SILKWIRE_ESC_AXDUMP"] ?? ""
                let drawer: AlexandriaState.Drawer? = which == "future" ? .future : which == "workbench" ? .workbench : which == "alexandria" ? .alexandria : nil
                if let drawer { library.setDrawer(drawer, open: true) }
                settle(host); print("drawer frames \(AgentTestWorkbench.drawerFrames) rows \(AgentTestWorkbench.rowFrames)"); dump(window, 0)
                func fields(_ view: NSView) { if let field = view as? NSTextField { print("NSTextField placeholder=\(field.placeholderString ?? "-") editable=\(field.isEditable) frame=\(field.convert(field.bounds, to: nil))") }; view.subviews.forEach(fields) }
                fields(host); exit(0)
            }
            func bodyPoint(_ panel: String) -> CGPoint? {
                // Inside the drawer, clear of its header and controls: low on its left, where nothing is drawn.
                guard let frame = AgentTestWorkbench.drawerFrames[panel] else { print("    (no \(panel) drawer frame)"); return nil }
                return CGPoint(x: frame.minX + 40, y: frame.maxY - 24)
            }
            func clickBody(_ panel: String) {
                guard let point = bodyPoint(panel) else { return }
                let hit = host.hitTest(host.convert(point, to: host.superview)).map { String(describing: type(of: $0)).prefix(60).description } ?? "nothing"
                print("    clicking the \(panel) drawer's body at (\(Int(point.x)), \(Int(point.y))) over \(hit)")
                click(window, host, point)
            }

            let cases: [EscCase] = [

            EscCase(name: "Future, freshly opened", drawer: .future, rail: "Open Future", draft: "Draft one", step: nil),
            EscCase(name: "Future, after clicking its body", drawer: .future, rail: "Open Future", draft: " two", step: { clickBody("future") }),
            EscCase(name: "Future, after typing in Add to Future…", drawer: .future, rail: "Open Future", draft: " three", step: {
            if let field = textField("Add to Future…", in: window) {
                click(window, at: NSPoint(x: field.midX, y: field.midY)); typeText("idea", in: window)
            } else { print("    (no Add to Future… field)") }
        }),
            EscCase(name: "Future, from an expanded card", drawer: .future, rail: "Open Future", draft: " four", step: {
            _ = press("Panels open one way", in: window)
            settle(host)
            check(cardValue("Panels open one way", in: window) == "Expanded", "Future, from an expanded card: the card is expanded (its value reads \(cardValue("Panels open one way", in: window) ?? "nothing"))")
        }),
            EscCase(name: "Future, after clicking back into the draft", drawer: .future, rail: "Open Future", draft: " five", step: { clickComposer(window) }),

            EscCase(name: "Workbench, freshly opened", drawer: .workbench, rail: "Open Forge", draft: " six", step: nil),
            EscCase(name: "Workbench, after clicking its body", drawer: .workbench, rail: "Open Forge", draft: " seven", step: { clickBody("workbench") }),
            EscCase(name: "Workbench, inside an open card", drawer: .workbench, rail: "Open Forge", draft: " eight", step: {
            _ = press("Panels open one way", in: window)
            print("    open card: \(WorkbenchPresenter.shared.openCard ?? "none")")
        }),
            EscCase(name: "Workbench, inside an open card after clicking its body", drawer: .workbench, rail: "Open Forge", draft: " nine", step: {
            _ = press("Panels open one way", in: window); settle(host)
            if let section = AgentTestWorkbench.shown["section.whatToBuild"] { click(window, host, CGPoint(x: section.maxX - 20, y: section.minY + 6)) }
            print("    open card: \(WorkbenchPresenter.shared.openCard ?? "none")")
        }),
            EscCase(name: "Workbench, after clicking back into the draft", drawer: .workbench, rail: "Open Forge", draft: " ten", step: { clickComposer(window) }),

            EscCase(name: "Alexandria, freshly opened", drawer: .alexandria, rail: "Open Alexandria", draft: " eleven", step: nil),
            EscCase(name: "Alexandria, after clicking its body", drawer: .alexandria, rail: "Open Alexandria", draft: " twelve", step: { clickBody("alexandria") }),
            EscCase(name: "Alexandria, on a page", drawer: .alexandria, rail: "Open Alexandria", draft: " thirteen", step: {
            _ = press("How the team works", in: window)
            settle(host)
            print("    reading a page: \(library.reading)")
        }),
            EscCase(name: "Alexandria, after clicking back into the draft", drawer: .alexandria, rail: "Open Alexandria", draft: " fourteen", step: { clickComposer(window) }),

            ]
            guard let chosen = cases.first(where: { $0.name == only }) else { throw nativeFailure("no case named \(only)") }
            let outcome = runCase(chosen.name, drawer: chosen.drawer, rail: chosen.rail, window: window, host: host, library: library, draftStart: chosen.draft, step: chosen.step)
            print("SUMMARY \(chosen.name): keyboard on \(outcome.focus); \(outcome.closed ? "closed" : "NOT closed") by \(outcome.handler)")
            WorkbenchPresenter.shared.openCard = nil
            unmount(window)
        } else {
            // MARK: 2. Two windows, each with its draft and its drawer open
            print("\nTwo windows")
            guard let (first, firstHost, firstLibrary) = mount(width: 2300, height: 1100) else { throw nativeFailure("first window not mounted") }
            guard let (second, secondHost, secondLibrary) = mount(width: 2300, height: 1100) else { throw nativeFailure("second window not mounted") }
            check(firstLibrary !== secondLibrary, "two windows, each with its own drawer state")
            for (drawer, rail, order) in [(AlexandriaState.Drawer.future, "Open Future", [1, 0]), (.workbench, "Open Forge", [0, 1]), (.alexandria, "Open Alexandria", [1, 0])] {
                let windows: [(PanelsEscRealWindow, NSView, AlexandriaState, String)] = [(first, firstHost, firstLibrary, "first"), (second, secondHost, secondLibrary, "second")]
                // A draft in each window (the same room, so one draft; each window keeps its own cursor),
                // and the drawer opened from each window's own rail.
                for (window, host, library, label) in windows {
                    if library.drawer != nil { library.setDrawer(library.drawer!, open: false); settle(host) }
                    clickComposer(window); typeText(" \(label)", in: window)
                }
                left(second); left(second) // the second window's cursor two characters back
                for (window, host, _, _) in windows { _ = press(rail, in: window); settle(host) }
                check(firstLibrary.drawer == drawer && secondLibrary.drawer == drawer, "two windows, \(drawerName(drawer)): open in both")
                for index in order {
                    let (window, host, library, label) = windows[index]
                    let (otherWindow, _, otherLibrary, otherLabel) = windows[1 - index]
                    let field = composer(window)
                    let cursorBefore = field?.selectedRange(), draftBefore = field?.string ?? ""
                    let otherOpen = otherLibrary.drawer
                    makeKey(window)
                    print("    \(label) window: keyboard on \(focus(window))")
                    AgentTestWorkbench.events.removeAll()
                    esc(window)
                    print("    Esc in the \(label) window → \(drawerName(library.drawer)) open there, \(drawerName(otherLibrary.drawer)) in the \(otherLabel); events \(AgentTestWorkbench.events.filter { $0.hasPrefix("key") })")
                    check(library.drawer == nil, "two windows, \(drawerName(drawer)): Esc in the \(label) window closes its drawer")
                    check(otherLibrary.drawer == otherOpen, "two windows, \(drawerName(drawer)): Esc in the \(label) window leaves the \(otherLabel) window's drawer as it was")
                    if library.drawer != nil { library.setDrawer(drawer, open: false); settle(host) }
                    pump(0.5)
                    check(window.firstResponder === field && field?.selectedRange() == cursorBefore && field?.string == draftBefore,
                          "two windows, \(drawerName(drawer)): the \(label) window's draft and cursor stay as they were")
                    let at = field?.selectedRange().location ?? 0
                    typeText("Q", in: window)
                    var expected = draftBefore
                    expected.insert("Q", at: expected.index(expected.startIndex, offsetBy: min(at, expected.count)))
                    if composer(window)?.string != expected { print("    expected “\(expected)” (cursor \(at)), got “\(composer(window)?.string ?? "-")”, cursor now \(composer(window)?.selectedRange().location ?? -1); the \(otherLabel) window shows “\(composer(otherWindow)?.string ?? "-")”") }
                    check(composer(window)?.string == expected, "two windows, \(drawerName(drawer)): the next character typed in the \(label) window lands at its cursor")
                    _ = otherWindow
                }
            }
            unmount(second); unmount(first)

        }

        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { print("\(failures) FAILED"); exit(1) }
        exit(0)
    }
}
