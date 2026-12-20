import AppKit
import SwiftUI
import Foundation

// Panels round 3 (Nov 24), fix 3: Esc in a composer that has no Esc action of its own. The chat
// draft of the open room has none, and neither has a second room's composer with live panes off.
// AttachmentTextView.cancelOperation then called NSTextView's, which doesn't exist: AppKit threw
// "unrecognized selector". The app's run loop logs that and carries on (Esc just does nothing),
// but it's still an exception on every such Esc, and this harness, which pumps events itself, stops
// on it: so on 6008c72 this suite crashes (exit 134), and on the fix it passes.
// Two rooms side by side in one offscreen window, live panes off; synthetic rooms only, nothing is
// sent and Jason's library is never opened. Keys go through the app's normal dispatch.

@MainActor private final class PanelsComposerEscTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-panels-composer-esc-tests-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Panels fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

/// The pointer as AppKit reports it, placed by the test (offscreen windows have no real pointer).
enum ComposerEscPointer {
    nonisolated(unsafe) static var screen = NSPoint.zero
    nonisolated(unsafe) static var buttons = 0
    static func install() {
        for (name, test) in [(#selector(getter: NSEvent.mouseLocation), #selector(getter: NSEvent.panelsComposerEsc_mouseLocation)),
                             (#selector(getter: NSEvent.pressedMouseButtons), #selector(getter: NSEvent.panelsComposerEsc_pressedMouseButtons))] {
            guard let original = class_getClassMethod(NSEvent.self, name), let replacement = class_getClassMethod(NSEvent.self, test) else { continue }
            method_exchangeImplementations(original, replacement)
        }
    }
}
extension NSEvent {
    @objc class var panelsComposerEsc_mouseLocation: NSPoint { ComposerEscPointer.screen }
    @objc class var panelsComposerEsc_pressedMouseButtons: Int { ComposerEscPointer.buttons }
}

/// An offscreen window that behaves like the key window under a pointer the test places.
private final class PanelsComposerEscWindow: NSWindow {
    var pointer = NSPoint.zero
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
    func place(_ location: NSPoint) { pointer = location; ComposerEscPointer.screen = convertPoint(toScreen: location) }
}

@main struct PanelsComposerEscTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        ComposerEscPointer.install()
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("PanelsComposerEsc-" + UUID().uuidString)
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
        let store = ConversationStore(directory: root, transportFactory: { _, _ in PanelsComposerEscTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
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
                for window in NSApp.windows where window is PanelsComposerEscWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func settle(_ host: NSView) { for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) } }
        func mount(width: CGFloat, height: CGFloat) -> (PanelsComposerEscWindow, NSHostingView<AnyView>, AlexandriaState)? {
            AlexandriaState.initialDrawer = nil
            AgentTestWorkbench.drawerFrames = [:]
            let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
            host.appearance = NSAppearance(named: .darkAqua)
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = PanelsComposerEscWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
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
        func mouse(_ window: PanelsComposerEscWindow, _ type: NSEvent.EventType, _ location: NSPoint) {
            window.place(location)
            if type == .leftMouseDown { ComposerEscPointer.buttons = 1 } else if type == .leftMouseUp { ComposerEscPointer.buttons = 0 }
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                 clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0) else { return }
            NSApp.postEvent(event, atStart: false)
            pump(0.02)
        }
        /// A real click at a point in the window's own (bottom-left) coordinates.
        func click(_ window: PanelsComposerEscWindow, at location: NSPoint) {
            mouse(window, .mouseMoved, location); pump(0.1)
            mouse(window, .leftMouseDown, location); pump(0.05)
            mouse(window, .leftMouseUp, location); pump(0.6)
        }
        /// A real click at a point in SwiftUI's global (top-left) space for this window's content.
        func click(_ window: PanelsComposerEscWindow, _ host: NSView, _ point: CGPoint) { click(window, at: host.convert(point, to: nil)) }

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
        func press(_ labelText: String, in window: PanelsComposerEscWindow) -> Bool {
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
        func clickComposer(_ window: PanelsComposerEscWindow) {
            guard let field = composer(window) else { print("    (no composer in the window)"); return }
            let frame = field.convert(field.visibleRect, to: nil)
            click(window, at: NSPoint(x: frame.maxX - 12, y: frame.midY))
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

        // MARK: Esc in each composer, no drawer open
        defaults.set(600.0, forKey: "room.width.v1"); defaults.set(600.0, forKey: "silo.width")
        defaults.set(SiloNavigator.encode(.init(openIDs: [team.id, claude.id], focusedID: team.id)), forKey: "silo.deck.v1")
        guard let (window, host, library) = mount(width: 1800, height: 1000) else { throw nativeFailure("window not mounted") }
        check(!store.livePanes, "live panes are off (the case the crash needs)")
        check(library.drawer == nil, "no drawer is open")
        for name in ["the second room's composer", "the open room's chat draft"] {
            // Chosen by role when it's clicked: the room beside the open one, then the open room.
            let open = store.conversation.id
            let room = name.hasPrefix("the second") ? ([team.id, claude.id].first { $0 != open } ?? claude.id) : open
            guard let target = ComposerFocus.field(for: room, in: window) else { check(false, "\(name) is in the window"); continue }
            if name.hasPrefix("the second") {
                // With live panes off, a click on the second room's composer runs its room switch
                // instead (onActivate), so the keyboard reaches it the other ways it can: Tab, or a
                // focus request. It's placed there directly, as in round 2; Esc is still a real key.
                window.makeFirstResponder(target); settle(host)
            } else {
                let frame = target.convert(target.visibleRect, to: nil)
                click(window, at: NSPoint(x: frame.maxX - 12, y: frame.midY))
                if window.firstResponder !== target {
                    // An offscreen test app is never active, and AppKit doesn't pass a first click to
                    // a text view in an inactive app, so the click itself may not move the keyboard.
                    print("    (the click didn't move the keyboard into the draft; placing it there)")
                    window.makeFirstResponder(target); settle(host)
                }
            }
            guard let field = window.firstResponder as? AttachmentTextView else { check(false, "clicking \(name) puts the keyboard in a composer"); continue }
            func title(_ id: UUID?) -> String { id == claude.id ? "Claude's room" : id == team.id ? "Collaboration" : "another room" }
            print("    \(name.hasPrefix("the second") ? "put the keyboard in" : "clicked") \(title(room))'s composer; the keyboard is in \(title(ComposerFocus.room(of: field)))'s, and the open room is \(title(store.conversation.id))")
            check(name.hasPrefix("the second") ? ComposerFocus.room(of: field) != store.conversation.id : ComposerFocus.room(of: field) == store.conversation.id,
                  "the keyboard is in \(name)")
            check(field.escape == nil, "\(name) has no Esc action of its own")
            typeText("Hello", in: window)
            let before = field.string, cursor = field.selectedRange()
            print("    keyboard on \(window.firstResponder === field ? name : String(describing: window.firstResponder.map { type(of: $0) })), draft “\(field.string)”; pressing Esc")
            esc(window)
            print("    still running after Esc in \(name)")
            check(true, "Esc in \(name) doesn't stop the app")
            check(field.string == before && field.selectedRange() == cursor && window.firstResponder === field, "\(name) keeps its text, cursor and the keyboard")
            typeText("!", in: window)
            check(field.string == before + "!", "the next character typed lands in \(name)")
        }
        settle(host)
        unmount(window)
        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { print("\(failures) FAILED"); exit(1) }
        exit(0)
    }
}
