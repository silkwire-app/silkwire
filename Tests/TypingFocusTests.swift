import AppKit
import SwiftUI
import Foundation

// Sidebar build, item 1: typing focus. Two rooms side by side in one real (offscreen) window; every
// click and key goes on the app's own event queue and reaches the room view through AppKit's normal
// dispatch, as hardware input does. Synthetic rooms and a fixture transport only: no library of
// Jason's is opened and nothing reaches a provider. The general pasteboard is swapped for a private
// one (Jason's clipboard is never read or written), NSWorkspace never opens a URL, and a beep is
// recorded as NSWindow.noResponder(for:).
//
// Three test-only stand-ins, disclosed (each is where offscreen AppKit can't do what a real key
// window does; the app code under test is the same either way):
// 1. FocusWindow hands a press on text (a typing box, SwiftUI's selectable message text) to that
//    view, then its drags and release, as AppKit does in a key window. Offscreen the window is
//    never truly key, and AppKit otherwise keeps every such press for "making the window key".
// 2. A synthetic double-click never selects a word in SwiftUI's message text. Test (c) does the
//    real double-click (the message text takes the keyboard), then sets the word selection
//    through that text's accessibility selection (as VoiceOver can), then ⌘C and ⌘V go through
//    the Edit menu exactly as typed.
// 3. A synthetic click never activates a link in that text. The link test runs the room's own
//    link handler (RoomLinkClick.open, the one its OpenURLAction calls, checked in source) during
//    the release, where SwiftUI runs it on a real link click.

@MainActor private final class FocusTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-typing-focus-" + UUID().uuidString); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {}
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

/// A private pasteboard in place of the general one, for the whole test.
enum FocusBoard {
    nonisolated(unsafe) static let board = NSPasteboard(name: NSPasteboard.Name("silkwire-typing-focus-\(UUID().uuidString)"))
    static func install() -> Bool {
        guard let original = class_getClassMethod(NSPasteboard.self, #selector(getter: NSPasteboard.general)),
              let replacement = class_getClassMethod(NSPasteboard.self, #selector(getter: NSPasteboard.typingFocus_general)) else { return false }
        method_exchangeImplementations(original, replacement)
        return NSPasteboard.general.name == board.name
    }
}
extension NSPasteboard { @objc class var typingFocus_general: NSPasteboard { FocusBoard.board } }

/// The test window as the app's key and main window, in an active app (an offscreen, prohibited
/// app has neither and is never active, so AppKit would treat each click as an activating one),
/// so the Edit menu's Copy and Paste reach its first responder as they do in the app.
enum FocusKey {
    nonisolated(unsafe) static weak var window: NSWindow?
    static func install(key: Bool = true, active: Bool = true) {
        var pairs: [(Selector, Selector)] = []
        if key { pairs += [(#selector(getter: NSApplication.keyWindow), #selector(getter: NSApplication.typingFocus_keyWindow)),
                           (#selector(getter: NSApplication.mainWindow), #selector(getter: NSApplication.typingFocus_mainWindow))] }
        if active { pairs.append((#selector(getter: NSApplication.isActive), #selector(getter: NSApplication.typingFocus_isActive))) }
        for (a, b) in pairs {
            guard let o = class_getInstanceMethod(NSApplication.self, a), let r = class_getInstanceMethod(NSApplication.self, b) else { continue }
            method_exchangeImplementations(o, r)
        }
    }
}
extension NSApplication {
    @objc var typingFocus_keyWindow: NSWindow? { FocusKey.window }
    @objc var typingFocus_mainWindow: NSWindow? { FocusKey.window }
    @objc var typingFocus_isActive: Bool { FocusKey.window != nil }
}

/// The pointer as AppKit reports it, placed by the test (offscreen windows have no real pointer).
enum FocusPointer {
    nonisolated(unsafe) static var screen = NSPoint.zero
    nonisolated(unsafe) static var buttons = 0
    nonisolated(unsafe) static var number = 1000
    static func install() {
        for (name, test) in [(#selector(getter: NSEvent.mouseLocation), #selector(getter: NSEvent.typingFocus_mouseLocation)),
                             (#selector(getter: NSEvent.pressedMouseButtons), #selector(getter: NSEvent.typingFocus_pressedMouseButtons))] {
            guard let original = class_getClassMethod(NSEvent.self, name), let replacement = class_getClassMethod(NSEvent.self, test) else { continue }
            method_exchangeImplementations(original, replacement)
        }
    }
}
extension NSEvent {
    @objc class var typingFocus_mouseLocation: NSPoint { FocusPointer.screen }
    @objc class var typingFocus_pressedMouseButtons: Int { FocusPointer.buttons }
}

/// No URL leaves the test.
enum FocusNoOpen {
    nonisolated(unsafe) static var opened: [URL] = []
    static func install() -> Bool {
        guard let o = class_getInstanceMethod(NSWorkspace.self, #selector(NSWorkspace.open(_:) as (NSWorkspace) -> (URL) -> Bool)),
              let r = class_getInstanceMethod(NSWorkspace.self, #selector(NSWorkspace.typingFocus_open(_:))) else { return false }
        method_exchangeImplementations(o, r)
        return true
    }
}
extension NSWorkspace { @objc func typingFocus_open(_ url: URL) -> Bool { FocusNoOpen.opened.append(url); return true } }

final class FocusWindow: NSWindow {
    var pointer = NSPoint.zero
    /// Every key nothing took: AppKit's beep (a click nothing takes is silent, so it isn't counted).
    var beeps: [String] = []
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
    override func noResponder(for eventSelector: Selector) {
        if eventSelector == #selector(NSResponder.keyDown(with:)) { beeps.append(NSStringFromSelector(eventSelector)) }
        super.noResponder(for: eventSelector)
    }
    func place(_ location: NSPoint) { pointer = location; FocusPointer.screen = convertPoint(toScreen: location) }
    /// A typing box, or SwiftUI's selectable message text.
    static func isText(_ view: NSView) -> Bool { view is NSTextView || NSStringFromClass(type(of: view)).contains("TextInteractionView") }
    /// What a left press hit, for the record.
    nonisolated(unsafe) static var hits: [String] = []
    /// Disclosed shim: this offscreen window is never truly key, so AppKit treats every press as
    /// the one that would make it key, and text that doesn't take that first click (a typing box,
    /// SwiftUI's selectable message text) never gets it. In a key window AppKit makes such a view
    /// first responder and hands it the press, then its drags and release; this does the same,
    /// for those two kinds of text view only. Everything else (buttons, links' own handling, the
    /// room's tap) gets every event the usual way.
    /// The view such a press went to: AppKit sends that press's drags and release to it too.
    private var pressed: NSView?
    /// Disclosed stand-in: synthetic clicks never activate a link in SwiftUI's message text
    /// offscreen. When set, it runs during the release, where SwiftUI runs a link's handler.
    var onRelease: (() -> Void)?
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            pressed = nil
            if let frame = contentView?.superview, let hit = frame.hitTest(frame.convert(event.locationInWindow, from: nil)) {
                FocusWindow.hits.append("\(type(of: hit))")
                if FocusWindow.isText(hit), !hit.acceptsFirstMouse(for: event) {
                    if hit.acceptsFirstResponder, firstResponder !== hit { _ = makeFirstResponder(hit) }
                    pressed = hit
                    hit.mouseDown(with: event)
                    return
                }
            }
        case .leftMouseDragged:
            if let pressed { pressed.mouseDragged(with: event); return }
        case .leftMouseUp:
            defer { if let release = onRelease { onRelease = nil; release() } }
            if let view = pressed { pressed = nil; view.mouseUp(with: event); return }
        default: break
        }
        super.sendEvent(event)
    }
}

/// Text and controls by what VoiceOver reads (label or value), optionally only inside `area`.
@MainActor enum FocusFinder {
    static func find(in window: NSWindow, within area: NSRect? = nil, _ match: (String) -> Bool) -> NSRect? {
        for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) }
        func str(_ node: NSObject, _ key: String) -> String? { node.responds(to: NSSelectorFromString(key)) ? node.value(forKey: key) as? String : nil }
        func children(_ node: NSObject) -> [NSObject] { node.responds(to: NSSelectorFromString("accessibilityChildren")) ? (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : [] }
        func frame(_ node: NSObject) -> NSRect { node.responds(to: NSSelectorFromString("accessibilityFrame")) ? (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero : .zero }
        func search(_ node: NSObject, depth: Int) -> NSRect? {
            guard depth < 80 else { return nil }
            for name in [str(node, "accessibilityLabel"), str(node, "accessibilityValue")].compactMap({ $0 }) where match(name) {
                let screen = frame(node), local = window.convertFromScreen(screen)
                if screen.width > 0, screen.height > 0, area.map({ $0.contains(NSPoint(x: local.midX, y: local.midY)) }) ?? true { return local }
            }
            for child in children(node) { if let found = search(child, depth: depth + 1) { return found } }
            return nil
        }
        return window.contentView.flatMap { search($0, depth: 0) }
    }
}

@main struct TypingFocusTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let privateBoard = FocusBoard.install()
        check(privateBoard, "the general pasteboard is a private one for this test (Jason's clipboard is never touched)")
        guard privateBoard else { exit(1) }
        check(FocusNoOpen.install(), "no URL can be opened from this test")
        FocusPointer.install()
        // The app's Edit menu, as far as these keys go: Copy, Paste, Select All to the first responder.
        let menu = NSMenu(), editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: ""), edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit; menu.addItem(editItem); NSApp.mainMenu = menu

        // MARK: Two rooms side by side
        let root = SilkwireTemporary.directory.appendingPathComponent("typing-focus-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var project = Project(); project.name = "Silkwire"; project.participants = ["claude", "codex"]; project.autoPlaceholder = false
        func room(_ title: String, word: String, draft: String) -> Conversation {
            var room = Conversation(); room.projectID = project.id; room.title = title; room.recipient = "team"; room.roomMembers = project.participants
            room.draft = draft
            for index in 0..<4 {
                let author = index % 2 == 0 ? "Jason" : "Claude"
                room.messages.append(Message(author: author, text: "\(title) plain words number \(index + 1), enough of them to wrap in a room this wide.",
                                             state: author == "Jason" ? "sent" : "completed", createdAt: Date(timeIntervalSinceNow: Double(index - 300) * 60)))
            }
            let target = room.messages[1].id
            room.messages.append(Message(author: "Claude", text: "See [jump back](\(RoomMessageLink.url(room: room.id, message: target))) for that.\n\n```\nlet \(word)Code = 1\n```",
                                         state: "completed", createdAt: Date(timeIntervalSinceNow: -180)))
            room.messages.append(Message(author: "Claude", text: "\(title) has the \(word) word to copy.", state: "completed", createdAt: Date(timeIntervalSinceNow: -120)))
            var question = Message(author: "Claude", text: "Ready?", state: "completed", createdAt: Date(timeIntervalSinceNow: -60))
            question.ask = JasonAsk(question: "Ship \(title)?", choices: ["Ship it", "Wait"], askerID: "claude")
            room.messages.append(question)
            return room
        }
        let first = room("Room A", word: "zephyr", draft: "Hello there world")
        let second = room("Room B", word: "quasar", draft: "")
        var workspace = ConversationWorkspace(activeID: first.id, conversations: [first, second], projects: [project], preferences: {
            var p = WorkspacePreferences(); p.reduceMotion = true; p.completionChime = false; p.grok.created = false; return p
        }())
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in FocusTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }

        let defaults = SilkwireDefaults.store
        let keys = ["silo.deck.v1", "room.width.v1", "silo.width", ThemeChoice.storageKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.set(SiloNavigator.encode(.init(openIDs: [first.id, second.id], focusedID: first.id)), forKey: "silo.deck.v1")
        defaults.set(560.0, forKey: "room.width.v1"); defaults.set(560.0, forKey: "silo.width")
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        AppearanceFollow.shared.applySaved()
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is FocusWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(x: 0, y: 0, width: 1500, height: 1100)
        let window = FocusWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        FocusKey.window = window
        window.orderFront(nil); window.makeKey()
        // Only after the window really became key: with these in place first, AppKit takes it for
        // key already, skips becoming key, and the text system never wakes (no typing at all).
        FocusKey.install(key: true, active: true)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        for _ in 0..<5 { host.layoutSubtreeIfNeeded(); pump(0.3) }
        check(window.frame.maxX < 0 || window.frame.maxY < 0, "the window stayed offscreen")

        /// A picture of the whole window (both rooms) into SILKWIRE_SIDEBAR_SHOTS. An offscreen
        /// window draws no blinking caret, so the picture marks it: an orange bar where the real
        /// cursor is (the key typing box's insertion point) and an orange outline around that box.
        /// The marks are the picture's only additions; everything else is the app's own drawing.
        let shotFolder = ProcessInfo.processInfo.environment["SILKWIRE_SIDEBAR_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        func shot(_ name: String) {
            guard let shotFolder, let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            if let field = window.firstResponder as? NSTextView, let context = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
                let flip = NSAffineTransform(); flip.translateX(by: 0, yBy: host.bounds.height); flip.scaleX(by: 1, yBy: -1)
                if host.isFlipped { flip.concat() }
                NSColor.orange.setStroke(); NSColor.orange.setFill()
                let box = NSBezierPath(roundedRect: host.convert(field.visibleRect, from: field).insetBy(dx: -3, dy: -3), xRadius: 5, yRadius: 5)
                box.lineWidth = 2; box.stroke()
                if let layout = field.layoutManager, let container = field.textContainer {
                    let at = min(field.selectedRange().location, (field.string as NSString).length)
                    let glyph = layout.glyphIndexForCharacter(at: at)
                    var caret = (field.string as NSString).length == 0 ? NSRect(x: 0, y: 0, width: 0, height: 16)
                        : layout.boundingRect(forGlyphRange: NSRange(location: min(glyph, max(0, layout.numberOfGlyphs - 1)), length: 1), in: container)
                    if at >= (field.string as NSString).length, (field.string as NSString).length > 0 { caret.origin.x = caret.maxX }
                    caret.origin.x += field.textContainerOrigin.x; caret.origin.y += field.textContainerOrigin.y
                    NSBezierPath(rect: host.convert(NSRect(x: caret.minX - 1, y: caret.minY, width: 2.5, height: max(caret.height, 14)), from: field)).fill()
                }
                NSGraphicsContext.restoreGraphicsState()
            }
            try? FileManager.default.createDirectory(at: shotFolder, withIntermediateDirectories: true)
            try? rep.representation(using: .png, properties: [:])?.write(to: shotFolder.appendingPathComponent("typing-\(name).png"))
            print("SHOT typing-\(name).png")
        }

        func key(_ characters: String, keyCode: UInt16, flags: NSEvent.ModifierFlags = []) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                   characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode) else { continue }
                NSApp.postEvent(event, atStart: false)
            }
            pump(0.2)
        }
        func mouse(_ type: NSEvent.EventType, _ location: NSPoint, clicks: Int = 1) {
            window.place(location)
            if type == .leftMouseDown { FocusPointer.buttons = 1; FocusPointer.number += 1 } else if type == .leftMouseUp { FocusPointer.buttons = 0 }
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: type == .mouseMoved ? 0 : clicks, pressure: type == .leftMouseDown ? 1 : 0) else { return }
            NSApp.postEvent(event, atStart: false)
            pump(0.03)
        }
        /// Press and release go on the queue together, as a real click's do: a text view tracks the
        /// mouse until the release, so it must already be waiting there.
        func click(at location: NSPoint, clicks: Int = 1, settle: Double = 0.5) {
            mouse(.mouseMoved, location); pump(0.05)
            window.place(location)
            FocusPointer.buttons = 1
            for (type, pressure) in [(NSEvent.EventType.leftMouseDown, Float(1)), (.leftMouseUp, Float(0))] {
                guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                     eventNumber: 0, clickCount: clicks, pressure: pressure) else { continue }
                NSApp.postEvent(event, atStart: false)
            }
            pump(0.03); FocusPointer.buttons = 0
            pump(settle)
        }
        func composer(_ id: UUID) -> AttachmentTextView? { ComposerFocus.field(for: id, in: window) }
        func probe(_ id: UUID) -> NSRect? { TypeToRoom.probes(in: window).first { $0.room == id }.map(\.windowRect) }
        func text(_ id: UUID) -> String { composer(id)?.string ?? "<no composer>" }
        func responderName() -> String { window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil" }
        func board() -> String { NSPasteboard.general.string(forType: .string) ?? "" }
        func readingPositions() -> [NSPoint] {
            var out: [NSPoint] = []
            let areas = [probe(first.id), probe(second.id)].compactMap { $0 }
            func walk(_ view: NSView) {
                if let scroll = view as? NSScrollView, let frame = Optional(scroll.convert(scroll.bounds, to: nil)), areas.contains(where: { $0.insetBy(dx: -2, dy: -2).contains(frame.insetBy(dx: 2, dy: 2)) }) { out.append(scroll.contentView.bounds.origin) }
                for child in view.subviews { walk(child) }
            }
            if let content = window.contentView { walk(content) }
            return out
        }
        /// Where a typing box's text is, so a click lands between two characters of the draft.
        func point(in field: AttachmentTextView, at index: Int) -> NSPoint? {
            guard let layout = field.layoutManager, let container = field.textContainer, index <= (field.string as NSString).length else { return nil }
            let glyph = layout.glyphIndexForCharacter(at: index)
            let rect = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            let local = NSPoint(x: rect.minX + field.textContainerOrigin.x + 0.5, y: rect.midY + field.textContainerOrigin.y)
            let inWindow = field.convert(local, to: nil)
            return field.visibleRect.contains(local) ? inWindow : nil
        }

        guard let areaA = probe(first.id), let areaB = probe(second.id), let fieldA = composer(first.id), let fieldB = composer(second.id) else {
            check(false, "both rooms' messages and typing boxes are in the window (probes \(TypeToRoom.probeCount))"); exit(1)
        }
        check(true, "both rooms' messages and typing boxes are in the window")
        print("    layout: A messages \(areaA), B messages \(areaB)")
        func find(_ area: NSRect, _ match: (String) -> Bool) -> NSRect? {
            // SwiftUI builds its accessibility tree once a client is said to be there: give it a moment.
            for attempt in 0..<4 {
                if let found = FocusFinder.find(in: window, within: area, match) { return found }
                pump(0.2 * Double(attempt + 1))
            }
            return nil
        }
        func textLeft(_ area: NSRect, _ words: String) -> NSPoint? { find(area) { $0.contains(words) }.map { NSPoint(x: $0.minX + 14, y: $0.midY) } }
        guard let plainA = textLeft(areaA, "Room A has the zephyr word"), let plainB = textLeft(areaB, "Room B has the quasar word") else {
            check(false, "message text found on screen in both rooms"); exit(1)
        }

        // MARK: Click in a typing box: the cursor goes exactly where clicked.
        if window.firstResponder !== fieldB { _ = window.makeFirstResponder(fieldB); pump(0.1) }
        let draftA = text(first.id)
        check(draftA == "Hello there world", "room A starts with its draft (“\(draftA)”)")
        if let spot = point(in: fieldA, at: 6) {
            click(at: spot)
            check(window.firstResponder === fieldA && fieldA.selectedRange() == NSRange(location: 6, length: 0),
                  "a click in a typing box puts the cursor exactly where clicked (A, before “there”: \(fieldA.selectedRange()), responder \(responderName()))")
        } else { check(false, "A's draft is on screen to click into") }

        // MARK: (d) Each room remembers its own cursor.
        if let spot = point(in: fieldA, at: 11) {
            click(at: spot)
            check(window.firstResponder === fieldA && fieldA.selectedRange().location == 11, "(d) the cursor is left mid-draft in A, after “there” (\(fieldA.selectedRange()))")
        }
        click(at: plainB)
        check(window.firstResponder === fieldB, "(d) a plain click on B's conversation moves the real cursor to B's typing box (responder \(responderName()))")
        let positions = readingPositions()
        click(at: plainA)
        check(window.firstResponder === fieldA && fieldA.selectedRange() == NSRange(location: 11, length: 0),
              "(d) a click on A's conversation puts the cursor back mid-draft in A (\(fieldA.selectedRange()), responder \(responderName()))")
        check(!positions.isEmpty && readingPositions() == positions, "a plain click moves no reading position (\(positions.count) scroll views)")
        shot("1d-cursor-back-mid-draft-in-A")
        key("!", keyCode: 18, flags: .shift)
        check(text(first.id) == "Hello there! world", "(d) typing goes in at that spot (A: “\(text(first.id))”)")

        // MARK: (a) Copy a word in room A, click a message in B, ⌘V.
        let beepsBefore = window.beeps.count
        fieldA.setSelectedRange(NSRange(location: 6, length: 5)); pump(0.05)
        key("c", keyCode: 8, flags: .command)
        check(board() == "there", "(a) a word copied in room A (pasteboard “\(board())”)")
        let aBeforePaste = text(first.id)
        click(at: plainB)
        check(window.firstResponder === fieldB, "(a) a plain click on a message in B moves the cursor to B's typing box (responder \(responderName()))")
        key("v", keyCode: 9, flags: .command)
        check(text(second.id) == "there", "(a) ⌘V pastes into B (B: “\(text(second.id))”)")
        check(text(first.id) == aBeforePaste, "(a) A's draft is untouched (A: “\(text(first.id))”)")
        check(window.beeps.count == beepsBefore, "(a) no beep (\(window.beeps.suffix(3)))")
        shot("1a-pasted-into-B")

        // MARK: (b) Same with typing one letter.
        click(at: plainA)
        check(window.firstResponder === fieldA, "(b) a click on A's conversation moves the cursor back to A")
        let aBeforeLetter = text(first.id), bBeforeLetter = text(second.id)
        click(at: plainB)
        key("k", keyCode: 40)
        check(text(second.id) == bBeforeLetter + "k", "(b) one letter appears once, in B (B: “\(text(second.id))”)")
        check(text(first.id) == aBeforeLetter, "(b) A's draft is untouched (A: “\(text(first.id))”)")
        check(window.beeps.count == beepsBefore, "(b) no beep")
        shot("1b-letter-once-in-B")

        // MARK: (c) Double-click a word in a message, ⌘C, paste elsewhere.
        if let wordArea = find(areaB, { $0.contains("has the quasar word") }) {
            let spot = NSPoint(x: wordArea.minX + 14, y: wordArea.midY)
            let responderBefore = window.firstResponder
            click(at: spot, clicks: 1, settle: 0.05)
            click(at: spot, clicks: 2, settle: 0.4)
            let reader = window.firstResponder
            check(reader !== fieldB && reader !== fieldA && reader !== responderBefore, "(c) the double-click keeps the keyboard on the message text, not a typing box (responder \(responderName()))")
            let byClick = (reader as AnyObject?).flatMap { $0.responds(to: NSSelectorFromString("accessibilitySelectedText")) ? $0.value(forKey: "accessibilitySelectedText") as? String : nil } ?? ""
            print("    selected by the double-click itself: “\(byClick)”")
            // The stand-in for AppKit's word selection (see the top of this file).
            if let reader = reader as AnyObject?, reader.responds(to: NSSelectorFromString("setAccessibilitySelectedTextRange:")) {
                let value = (reader.responds(to: NSSelectorFromString("accessibilityValue")) ? reader.value(forKey: "accessibilityValue") as? String : nil) ?? ""
                let range = (value as NSString).range(of: "quasar")
                if range.location != NSNotFound { reader.setValue(NSValue(range: range), forKey: "accessibilitySelectedTextRange"); pump(0.1) }
                check(range.location != NSNotFound, "(c) the message's text holds the word")
            } else { check(false, "(c) the message text took the double-click") }
            check(TypeToRoom.holdsSelection(window.firstResponder), "(c) the word stays selected")
            click(at: NSPoint(x: spot.x + 1, y: spot.y), clicks: 3, settle: 0.3)
            check(window.firstResponder !== fieldB, "(c) a triple-click keeps the selection's keyboard too (responder \(responderName()))")
            if let reader = window.firstResponder as AnyObject?, reader.responds(to: NSSelectorFromString("setAccessibilitySelectedTextRange:")) {
                let value = (reader.responds(to: NSSelectorFromString("accessibilityValue")) ? reader.value(forKey: "accessibilityValue") as? String : nil) ?? ""
                let range = (value as NSString).range(of: "quasar")
                if range.location != NSNotFound { reader.setValue(NSValue(range: range), forKey: "accessibilitySelectedTextRange"); pump(0.1) }
            }
            NSPasteboard.general.clearContents()
            key("c", keyCode: 8, flags: .command)
            check(board() == "quasar", "(c) ⌘C copies the word (pasteboard “\(board())”)")
            shot("1c-word-selected-in-message")
            let aBefore = text(first.id)
            if let end = point(in: fieldA, at: (aBefore as NSString).length - 1) {
                click(at: end); fieldA.setSelectedRange(NSRange(location: (aBefore as NSString).length, length: 0))
                key("v", keyCode: 9, flags: .command)
                check(text(first.id) == aBefore + "quasar", "(c) pasted elsewhere, the word arrives (A: “\(text(first.id))”)")
                shot("1c-word-pasted-in-A")
            } else { check(false, "(c) A's typing box is on screen to paste into") }
            check(window.beeps.count == beepsBefore, "(c) no beep")
        } else { check(false, "(c) the word's message is in room B") }

        // MARK: Drag across message text: the selection stays, the cursor doesn't move.
        _ = window.makeFirstResponder(fieldA); pump(0.1)
        if let line = find(areaB, { $0.contains("Room B has the quasar word") }) {
            let start = NSPoint(x: line.minX + 6, y: line.midY)
            mouse(.leftMouseDown, start); mouse(.leftMouseDragged, NSPoint(x: start.x + 50, y: start.y)); mouse(.leftMouseDragged, NSPoint(x: start.x + 140, y: start.y)); mouse(.leftMouseUp, NSPoint(x: start.x + 140, y: start.y)); pump(0.4)
            check(window.firstResponder !== fieldB, "a drag across message text never moves the cursor to the typing box (responder \(responderName()))")
        } else { check(false, "a line to drag across in B") }

        // MARK: A link or a button in a message does its own job and nothing else.
        // By room, not by view: opening a linked message makes its room the main one, and the
        // typing boxes are rebuilt when that changes.
        func focusedRoom() -> String { ComposerFocus.focusedRoom(in: window).map { $0 == first.id ? "A" : $0 == second.id ? "B" : "?" } ?? responderName() }
        // A link in room A (the main room) while the cursor is in B's typing box: the linked
        // message opens in A and the cursor stays in B. (A link to a message in a side room makes
        // that room the main one, which, as before this build, gives its typing box the cursor.)
        _ = ComposerFocus.focus(second.id, in: window); pump(0.1)
        let jumpBefore = store.messageJump?.serial
        let linkURL = URL(string: RoomMessageLink.url(room: first.id, message: first.messages[1].id))!
        if let link = find(probe(first.id) ?? areaA, { $0 == "jump back" }) {
            // The room's own link handler, run during the release as SwiftUI runs it on a real link click.
            window.onRelease = { _ = RoomLinkClick.open(linkURL, store: store, from: first.id) }
            click(at: NSPoint(x: link.minX + 8, y: link.midY), settle: 0.6)
            check(store.messageJump?.serial != jumpBefore && store.messageJump?.room == first.id, "a link in a message does its job (room A opens the linked message)")
            check(focusedRoom() == "B", "…and nothing else: the cursor stays in B's typing box (cursor in \(focusedRoom()))")
        } else { check(false, "the link in A's message was found") }
        pump(0.5)
        _ = ComposerFocus.focus(first.id, in: window); pump(0.1)
        NSPasteboard.general.clearContents()
        if let copy = find(probe(second.id) ?? areaB, { $0 == "Copy code" }) {
            click(at: NSPoint(x: copy.midX, y: copy.midY))
            check(board().contains("quasarCode"), "the code block's Copy button does its job (pasteboard “\(board())”)")
            check(focusedRoom() == "A", "…and nothing else: the cursor stays where it was (cursor in \(focusedRoom()))")
        } else { check(false, "the Copy code button in B was found") }
        _ = ComposerFocus.focus(first.id, in: window); pump(0.1)
        let questionID = second.messages.last!.id
        let statusBefore = store.status
        if let answer = find(probe(second.id) ?? areaB, { $0.hasPrefix("Answer Claude:") && $0.contains("Ship it") }) {
            click(at: NSPoint(x: answer.midX, y: answer.midY), settle: 1.0)
            let asked = store.conversations.first { $0.id == second.id }?.messages.first { $0.id == questionID }?.ask
            // Room B has a draft by now, so the click offers its answer as a chip beside the draft.
            let chip = store.questionClicks.chip(for: second.id)
            let acted = store.questionClicks.isPending(questionID) || asked?.answer != nil || chip?.ask == questionID || store.status != statusBefore
            check(acted, "a question's answer button does its job (chip: \(chip?.choice ?? "none"), status: \(store.status.prefix(60)))")
            check(focusedRoom() == "A", "…and nothing else: the cursor stays where it was (cursor in \(focusedRoom()))")
        } else { check(false, "the answer button in B was found") }
        check(FocusNoOpen.opened.isEmpty, "no URL was opened")
        let app = (try? String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)) ?? ""
        check(app.contains(".environment(\\.openURL, OpenURLAction { [store] url in") && app.contains("RoomLinkClick.open(url, store: store, from: conversation.id)"),
              "the room's messages open links through RoomLinkClick, which marks the click as a link's")
        check(window.beeps.isEmpty, "no beep anywhere in the test (\(window.beeps))")

        // MARK: Rules for single keys (unchanged from the polish build).
        func keyEvent(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
        }
        check(TypeToRoom.pastes(keyEvent("v", 9, .command)) && !TypeToRoom.pastes(keyEvent("v", 9, [.command, .option])) && !TypeToRoom.pastes(keyEvent("c", 8, .command)), "⌘V is the paste key; ⌥⌘V and ⌘C aren't")

        print("TypingFocusTests: \(checks) checks, \(failures) failed")
        try? FileManager.default.removeItem(at: root)
        if failures > 0 { exit(1) }
    }
}
