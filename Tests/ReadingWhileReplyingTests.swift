import AppKit
import SwiftUI
import Foundation

// Beta 16 must-fix: once the reader scrolls, clicks or selects in a room, new words and new replies
// never move what they're reading, and a whole long prompt can be selected and copied while two
// teammates are replying. One real (offscreen) room window, posted mouse and keyboard events, a
// synthetic library, teammates' words from this file.
//
// Disclosed stand-ins, because an offscreen window is never the Mac's key window: the hosting view
// accepts the first click, the window and app report themselves key and active, and the pointer is
// where the test puts it. The general pasteboard is a private one for the whole run.
//
// SILKWIRE_REPLIES_SHOTS=<folder> saves pictures.

@MainActor final class ReadingTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [(request: String, text: String)] = []
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-reading-" + UUID().uuidString, started: false); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { prompts.append((requestID.lowercased(), text)) }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
    func say(_ text: String) { eventHandler?(.delta(text)) }
    func end() { eventHandler?(.finished(status: "completed", message: nil)) }
}

enum ReadingShims {
    nonisolated(unsafe) static let board = NSPasteboard(name: NSPasteboard.Name("silkwire-reading-\(UUID().uuidString)"))
    nonisolated(unsafe) static weak var window: NSWindow?
    nonisolated(unsafe) static var pointer = NSPoint.zero
    nonisolated(unsafe) static var buttons = 0
    static func swap(_ type: AnyClass, _ a: Selector, _ b: Selector, classMethod: Bool) -> Bool {
        guard let o = classMethod ? class_getClassMethod(type, a) : class_getInstanceMethod(type, a), let r = classMethod ? class_getClassMethod(type, b) : class_getInstanceMethod(type, b) else { return false }
        method_exchangeImplementations(o, r); return true
    }
    static func installPasteboard() -> Bool {
        swap(NSPasteboard.self, #selector(getter: NSPasteboard.general), #selector(getter: NSPasteboard.reading_general), classMethod: true) && NSPasteboard.general.name == board.name
    }
    static func installPointer() -> Bool {
        swap(NSEvent.self, #selector(getter: NSEvent.mouseLocation), #selector(getter: NSEvent.reading_mouseLocation), classMethod: true)
            && swap(NSEvent.self, #selector(getter: NSEvent.pressedMouseButtons), #selector(getter: NSEvent.reading_pressedMouseButtons), classMethod: true)
    }
    static func installKey() -> Bool {
        swap(NSApplication.self, #selector(getter: NSApplication.keyWindow), #selector(getter: NSApplication.reading_keyWindow), classMethod: false)
            && swap(NSApplication.self, #selector(getter: NSApplication.mainWindow), #selector(getter: NSApplication.reading_mainWindow), classMethod: false)
            && swap(NSApplication.self, #selector(getter: NSApplication.isActive), #selector(getter: NSApplication.reading_isActive), classMethod: false)
    }
}
extension NSPasteboard { @objc class var reading_general: NSPasteboard { ReadingShims.board } }
extension NSEvent {
    @objc class var reading_mouseLocation: NSPoint { ReadingShims.pointer }
    @objc class var reading_pressedMouseButtons: Int { ReadingShims.buttons }
}
extension NSApplication {
    @objc var reading_keyWindow: NSWindow? { ReadingShims.window }
    @objc var reading_mainWindow: NSWindow? { ReadingShims.window }
    @objc var reading_isActive: Bool { true }
}
final class ReadingHost<Content: View>: NSHostingView<Content> { override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } }
final class ReadingWindow: NSWindow {
    var key = false
    var pointer = NSPoint.zero
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var isKeyWindow: Bool { key || super.isKeyWindow }
    override var isMainWindow: Bool { key || super.isMainWindow }
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
}
/// A wheel event placed over the transcript (a synthesized one has no window and no place in it).
final class ReadingWheel: NSEvent {
    private let inner: NSEvent, place: NSPoint
    init(_ event: NSEvent, at point: NSPoint) { inner = event; place = point; super.init() }
    required init?(coder: NSCoder) { nil }
    override var type: NSEvent.EventType { .scrollWheel }
    override var scrollingDeltaY: CGFloat { inner.scrollingDeltaY }
    override var locationInWindow: NSPoint { place }
}

@main struct ReadingWhileReplyingTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        guard ReadingShims.installPasteboard(), ReadingShims.installPointer() else { throw nativeFailure("A private pasteboard is required") }
        let menu = NSMenu(), editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: ""), edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit; menu.addItem(editItem); NSApp.mainMenu = menu
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_REPLIES_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }

        let root = SilkwireTemporary.directory.appendingPathComponent("reading-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
        var room = Conversation(); room.projectID = project.id; room.title = "Breakroom"; room.recipient = "eve"; room.roomMembers = project.participants
        for n in 0..<30 {
            let mine = n % 3 == 0
            room.messages.append(Message(author: mine ? "Jason" : n % 3 == 1 ? "Claude" : "Codex", text: mine ? "Earlier question \(n)." : "Earlier answer \(n). " + String(repeating: "It has enough plain words to take a few lines of the room. ", count: 5),
                                         state: mine ? "sent" : "completed", createdAt: Date(timeIntervalSinceNow: Double(n - 200) * 60)))
        }
        var short = Conversation(); short.projectID = project.id; short.title = "Short room"; short.recipient = "eve"; short.roomMembers = project.participants
        short.messages = [Message(author: "Jason", text: "A first question.", state: "sent", createdAt: Date(timeIntervalSinceNow: -900)),
                          Message(author: "Claude", text: "A first answer, in a room that fits on the screen.", state: "completed", createdAt: Date(timeIntervalSinceNow: -840))]
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room, short], projects: [project], preferences: {
            var p = WorkspacePreferences(); p.reduceMotion = true; p.completionChime = false; p.grok.created = false; p.chimeIn = false; p.readFirst = false; p.openFloor = true; return p
        }())
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        var made: [String: [ReadingTransport]] = [:]
        let store = ConversationStore(directory: root, transportFactory: { agent, _ in let t = ReadingTransport(); made[agent, default: []].append(t); return t }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        SilkwireDefaults.store.set(SiloNavigator.encode(.init(openIDs: [room.id], focusedID: room.id)), forKey: "silo.deck.v1")
        SilkwireDefaults.store.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        AppearanceFollow.shared.applySaved()
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)

        let host = ReadingHost(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
        host.appearance = NSAppearance(named: .darkAqua); host.frame = NSRect(x: 0, y: 0, width: 1180, height: 1400)
        let window = ReadingWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host; window.orderFront(nil); window.makeKey(); window.becomeKey(); window.key = true
        ReadingShims.window = window
        guard ReadingShims.installKey() else { throw nativeFailure("no key shim") }
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        var onTick: (() -> Void)?
        func pump(_ seconds: Double) {
            let end = Date().addingTimeInterval(seconds)
            repeat {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.005), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                onTick?()
            } while Date() < end
        }
        func wait(_ label: String, seconds: Double = 40, _ done: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !done() { guard Date() < deadline else { throw nativeFailure("Timed out: \(label). Status: \(store.status)") }; pump(0.02) }
        }
        pump(0.8)
        check(window.frame.maxX < 0 || window.frame.maxY < 0, "the window stayed offscreen")
        store.connect()
        try wait("connected") { !store.connecting && ["eve", "codex"].allSatisfy { store.seats[$0]?.state == "connected" } }
        guard let ui = RoomUIBook.mounted?.ui(room.id) else { throw nativeFailure("fixture room did not mount") }
        pump(0.5)

        // MARK: Input
        var number = 100
        func mouse(_ type: NSEvent.EventType, _ place: NSPoint, clicks: Int = 1) {
            window.pointer = place; ReadingShims.pointer = window.convertPoint(toScreen: place)
            if type == .leftMouseDown { ReadingShims.buttons = 1; number += 1 } else if type == .leftMouseUp { ReadingShims.buttons = 0 }
            if let event = NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                              eventNumber: number, clickCount: type == .mouseMoved ? 0 : clicks, pressure: type == .leftMouseUp || type == .mouseMoved ? 0 : 1) { NSApp.postEvent(event, atStart: false) }
        }
        func click(_ place: NSPoint) { mouse(.mouseMoved, place); pump(0.05); mouse(.leftMouseDown, place); pump(0.05); mouse(.leftMouseUp, place); pump(0.2) }
        func key(_ character: String, _ code: UInt16) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code) { NSApp.postEvent(event, atStart: false) }
            }
            pump(0.2)
        }
        func copy() { key("c", 8) }
        func selected() -> String {
            guard let reader = window.firstResponder as AnyObject?, reader.responds(to: NSSelectorFromString("accessibilitySelectedText")) else { return "" }
            return reader.value(forKey: "accessibilitySelectedText") as? String ?? ""
        }
        func find(rightOf edge: CGFloat = -1, _ match: (String) -> Bool) -> NSRect? {
            for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) }
            func text(_ node: NSObject, _ key: String) -> String { node.responds(to: NSSelectorFromString(key)) ? (node.value(forKey: key) as? String) ?? "" : "" }
            func search(_ node: NSObject, _ depth: Int) -> NSRect? {
                guard depth < 80 else { return nil }
                if match(text(node, "accessibilityLabel")) || match(text(node, "accessibilityValue")), let f = (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue, f.width > 0, f.height > 0, window.convertFromScreen(f).minX > edge { return window.convertFromScreen(f) }
                for child in node.responds(to: NSSelectorFromString("accessibilityChildren")) ? (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : [] { if let found = search(child, depth + 1) { return found } }
                return nil
            }
            return search(host, 0)
        }
        func transcript() -> NSScrollView? {
            // The room's own words: not the strip the rooms sit in, which is a scroll view around it.
            func search(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(search) }
            return search(host).filter { $0.bounds.width > 350 && $0.bounds.height > 300 && !($0.documentView is NSTextView) && ($0.documentView?.frame.height ?? 0) > $0.bounds.height + 40 }
                .min { $0.bounds.height * $0.bounds.width < $1.bounds.height * $1.bounds.width }
        }
        /// The middle of a row's visible words, in the window.
        func place(in id: UUID) -> NSPoint? {
            guard let scroll = transcript(), let frame = ui.rowFrames.frames[id] else { return nil }
            let box = scroll.convert(scroll.bounds, to: nil)
            return NSPoint(x: box.midX - 120, y: box.maxY - (max(frame.minY, 0) + min(frame.maxY, box.height)) / 2)
        }
        var shot = 0
        func picture(_ label: String) {
            guard let shots, let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true); shot += 1
            let file = String(format: "reading-%02d-%@.png", shot, label)
            try? rep.representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent(file)); print("SHOT " + file)
        }
        func latest(rightOf edge: CGFloat = -1) {
            for label in ["Back to recent ↓", "Latest ↓"] { if let frame = find(rightOf: edge, { $0 == label }) { click(NSPoint(x: frame.midX, y: frame.midY)); pump(0.6); return } }
        }

        // MARK: Two replies being written
        func ask(_ who: String, _ words: String) throws -> String {
            store.conversation.recipient = who; store.conversation.draft = words
            guard store.canSend else { throw nativeFailure("can't send: \(store.status)") }
            store.send()
            guard let id = store.conversation.messages.last(where: { $0.author == "Jason" && $0.text == words })?.requestId else { throw nativeFailure("no request") }
            return id
        }
        func holder(_ agent: String, _ request: String) -> ReadingTransport? { made[agent]?.first { $0.prompts.contains { $0.request == request.lowercased() } } }
        func reply(_ request: String, _ author: String) -> Message? { store.conversation.messages.first { $0.requestId == request && $0.author == author } }
        let prompt = (1...14).map { "Line \($0) of the long prompt asks for something in particular, in plain words, so every part of it can be checked." }.joined(separator: "\n")
        let r1 = try ask("eve", prompt), r2 = try ask("codex", "Codex, a second question.")
        try wait("both have work") { holder("eve", r1) != nil && holder("codex", r2) != nil }
        guard let eve = holder("eve", r1), let codex = holder("codex", r2), let promptID = store.conversation.messages.first(where: { $0.text == prompt })?.id else { throw nativeFailure("no seats") }
        var spoken = 0, streaming = false, codexToo = false
        var last = Date()
        onTick = {
            guard streaming, Date().timeIntervalSince(last) > 0.06 else { return }
            last = Date(); spoken += 1
            eve.say("Eve's sentence \(spoken) keeps coming. "); if spoken % 5 == 0 { eve.say("\n\n") }
            if codexToo { codex.say("Codex's sentence \(spoken) comes too. "); if spoken % 5 == 0 { codex.say("\n\n") } }
        }
        func newest() -> String { (reply(r1, names["eve"]!)?.text.count).map { "\($0) characters from Eve, \(reply(r2, "Codex")?.text.count ?? 0) from Codex" } ?? "" }
        /// The most a row moves while both teammates keep writing.
        func drift(of id: UUID, for seconds: Double) -> Double {
            guard let start = ui.rowFrames.frames[id]?.minY else { return .infinity }
            var most = 0.0; let end = Date().addingTimeInterval(seconds)
            while Date() < end { pump(0.05); most = max(most, ui.rowFrames.frames[id].map { abs(Double($0.minY - start)) } ?? .infinity) }
            return most
        }
        streaming = true; pump(2.5)
        check(!ui.followPaused, "the room follows Eve's reply before anyone touches it")
        picture("following")

        // MARK: A click holds the place
        guard let eveID = reply(r1, names["eve"]!)?.id, let spot = place(in: eveID) else { throw nativeFailure("Eve's reply isn't on the page") }
        click(spot)
        let before = newest()
        codexToo = true
        let clicked = drift(of: eveID, for: 5)
        check(clicked < 1, String(format: "after a click in the room, new words and a new reply don't move it (moved %.1f points; %@ → %@)", clicked, before, newest()))
        check(reply(r2, "Codex").map { (ui.rowFrames.frames[$0.id]?.height ?? 0) > 1 } ?? false, "Codex's reply is on the page while Eve's is still being written")
        picture("clicked")

        // MARK: Latest follows again
        latest(); pump(1)
        check(!ui.followPaused, "Latest follows the newest words again")

        // MARK: A scroll holds the place
        /// A turn of the wheel over the room (positive: back toward older words).
        func wheel(_ points: Int32) {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: points, wheel2: 0, wheel3: 0), let scroll = transcript(), let event = NSEvent(cgEvent: cg) else { check(false, "the room was there to scroll"); return }
            ScrollIntentObserver.Coordinator.deliverForAgentTest(ReadingWheel(event, at: scroll.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)), window: window)
            let clip = scroll.contentView, to = NSPoint(x: clip.bounds.origin.x, y: clip.bounds.origin.y + (clip.isFlipped ? -CGFloat(points) : CGFloat(points)))
            clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: to, size: clip.bounds.size)).origin); scroll.reflectScrolledClipView(clip); pump(0.3)
        }
        let from = ui.rowFrames.frames[eveID]?.minY ?? 0
        wheel(240)
        check((ui.rowFrames.frames[eveID]?.minY ?? 0) > from + 150, "the wheel moved the room back")
        let scrolled = drift(of: eveID, for: 3)
        check(scrolled < 1, String(format: "after a scroll back, new words don't move it (moved %.1f points)", scrolled))

        // MARK: Select and copy a whole long prompt while both are replying
        // Back to the prompt by its own link, which also opens the line it was folded to when clicked.
        _ = store.openMessage(room: room.id, message: promptID); pump(1.6)
        picture("prompt-found")
        if let folded = find({ $0.contains("Line 1 of the long prompt") }) { click(NSPoint(x: folded.midX, y: folded.midY)); pump(0.6) }
        for _ in 0..<10 { let y = ui.rowFrames.frames[promptID]?.minY ?? 0; if y <= 12 { break }; wheel(-Int32(min(120, y - 8))) }
        picture("prompt-open")
        guard let words = find({ $0.hasPrefix("Line 1 of") && $0.contains("Line 14 of") }) else { check(false, "the whole prompt is on the page to select"); print("ReadingWhileReplyingTests: \(checks) checks, \(failures) failed"); exit(1) }
        check(transcript().map { $0.convert($0.bounds, to: nil).contains(words) } ?? false, "the whole prompt is on screen (\(Int(words.height)) points tall, \(prompt.count) characters)")
        let start = NSPoint(x: words.minX + 1, y: words.maxY - 6), end = NSPoint(x: words.maxX - 2, y: words.minY + 5)
        let top = ui.rowFrames.frames[promptID]?.minY ?? 0
        func drag() {
            mouse(.mouseMoved, start); pump(0.1); mouse(.leftMouseDown, start); pump(0.1)
            for step in 1...40 { let t = CGFloat(step) / 40; mouse(.leftMouseDragged, NSPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)); pump(0.06) }
            pump(0.3); mouse(.leftMouseUp, end); pump(0.3)
        }
        // This window is never the Mac's real key window, and AppKit forgets along the way that it was
        // told it is; message text takes no drag in a window that isn't key. Said again here.
        window.makeKey(); window.becomeKey(); pump(0.3)
        let saidBefore = newest()
        drag()
        print("    the drag selected \(selected().count) characters; the keyboard is in \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "nothing")")
        picture("prompt-selected")
        NSPasteboard.general.clearContents()
        copy()
        let copied = NSPasteboard.general.string(forType: .string) ?? ""
        check(copied == prompt, "dragging over the whole prompt and ⌘C copies all of it (\(copied.count) of \(prompt.count) characters; \(saidBefore) → \(newest()))")
        check(abs((ui.rowFrames.frames[promptID]?.minY ?? .infinity) - top) < 1, "the prompt stayed put while it was selected")
        let held = drift(of: promptID, for: 3)
        NSPasteboard.general.clearContents(); copy()
        check(held < 1 && NSPasteboard.general.string(forType: .string) == prompt, String(format: "three seconds later it is still selected, in the same place (moved %.1f points)", held))

        streaming = false; onTick = nil; eve.end(); codex.end()
        try wait("the room settles") { !store.busy }

        // MARK: A room short enough to fit on screen
        check(store.selectConversation(short.id), "the short room opens")
        try wait("the short room is on the page") { store.conversation.id == short.id && (RoomUIBook.mounted?.ui(short.id).rowFrames.frames.count ?? 0) >= 2 }
        // Both rooms are side by side: room for the second one's buttons too.
        window.setContentSize(NSSize(width: 2000, height: 1400)); pump(0.8)
        guard let small = RoomUIBook.mounted?.ui(short.id) else { throw nativeFailure("no short room") }
        let r3 = try ask("eve", "Eve, a question in the short room."); pump(1)
        try wait("Eve has it") { holder("eve", r3) != nil }
        let answerID = short.messages[1].id
        func place() -> CGFloat { small.rowFrames.frames[answerID]?.minY ?? -1 }
        guard let answer = find({ $0.contains("in a room that fits") }) else { throw nativeFailure("no short answer") }
        window.makeKey(); window.becomeKey(); pump(0.2)
        let rested = place(); picture("short-room")
        mouse(.leftMouseDown, NSPoint(x: answer.midX, y: answer.midY)); pump(0.4)
        check(rested > 60 && abs(place() - rested) < 1, String(format: "in a short room, a press doesn't move the message under it (%.1f → %.1f points)", rested, place()))
        mouse(.leftMouseUp, NSPoint(x: answer.midX, y: answer.midY)); pump(0.4)
        check(small.followPaused && abs(place() - rested) < 1, "nor does letting go")
        var most: CGFloat = 0
        for n in 1...60 { holder("eve", r3)?.say("Eve's line \(n) in the short room has enough words to take a line.\n\n"); pump(0.05); most = max(most, abs(place() - rested)) }
        let longID = store.conversation.messages.last { $0.requestId == r3 && $0.author == names["eve"]! }?.id
        check(most < 1, String(format: "nor does a reply longer than the room (moved %.1f points)", Double(most)))
        check(longID.flatMap { small.rowFrames.frames[$0] }.map { $0.minY < small.rowFrames.viewport && $0.height > small.rowFrames.viewport } ?? false, "Eve's reply shows under it")
        picture("short-room-long-reply")
        latest(rightOf: answer.minX); check(!small.followPaused, "this room's Latest follows again"); holder("eve", r3)?.say("The last line."); pump(1.2)
        check((longID.flatMap { small.rowFrames.frames[$0] }?.maxY ?? .infinity) < small.rowFrames.viewport, "following again shows the newest words")
        picture("short-room-latest")
        holder("eve", r3)?.end(); try wait("the short room settles") { !store.busy }
        print("ReadingWhileReplyingTests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
