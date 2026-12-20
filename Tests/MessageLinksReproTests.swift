import AppKit
import SwiftUI
import Foundation
import Combine

// Beta 16 must-fix, items 2 and 3: the reproduction. Links in messages of one real (offscreen) room
// window, clicked with posted mouse events. SwiftUI itself finds the link under the pointer and opens
// it; nothing here calls the app's link handler. Synthetic library, no provider.
//
// Disclosed stand-ins, because an offscreen window is never the Mac's key window: the hosting view
// accepts the first click, and the window reports itself key. With those, an ordinary press and
// release on a link opens it, as in the app.
//
// SILKWIRE_REPLIES_SHOTS=<folder> saves pictures.

@MainActor final class LinksTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [(request: String, text: String)] = []
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-links-" + UUID().uuidString, started: false); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { prompts.append((requestID.lowercased(), text)) }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
    func say(_ text: String) { eventHandler?(.delta(text)) }
    func end() { eventHandler?(.finished(status: "completed", message: nil)) }
}

final class LinksHost<Content: View>: NSHostingView<Content> { override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } }
final class LinksWindow: NSWindow {
    var key = false
    var pointer = NSPoint.zero
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var isKeyWindow: Bool { key || super.isKeyWindow }
    override var isMainWindow: Bool { key || super.isMainWindow }
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
}
/// A wheel event placed over the transcript (a synthesized one has no window and no place in it).
final class LinksWheel: NSEvent {
    private let inner: NSEvent, place: NSPoint
    init(_ event: NSEvent, at point: NSPoint) { inner = event; place = point; super.init() }
    required init?(coder: NSCoder) { nil }
    override var type: NSEvent.EventType { .scrollWheel }
    override var scrollingDeltaY: CGFloat { inner.scrollingDeltaY }
    override var locationInWindow: NSPoint { place }
}
/// Nothing leaves the test: any address handed to the Mac is recorded, never opened.
enum LinksNoOpen {
    nonisolated(unsafe) static var opened: [URL] = []
    static func install() -> Bool {
        guard let o = class_getInstanceMethod(NSWorkspace.self, #selector(NSWorkspace.open(_:) as (NSWorkspace) -> (URL) -> Bool)),
              let r = class_getInstanceMethod(NSWorkspace.self, #selector(NSWorkspace.links_open(_:))) else { return false }
        method_exchangeImplementations(o, r); return true
    }
}
extension NSWorkspace { @objc func links_open(_ url: URL) -> Bool { LinksNoOpen.opened.append(url); return true } }

@main struct MessageLinksReproTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        guard LinksNoOpen.install() else { throw nativeFailure("Could not keep addresses inside the test") }
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_REPLIES_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }

        // MARK: One room: 120 messages, and an older part that was condensed away.
        let root = SilkwireTemporary.directory.appendingPathComponent("message-links-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
        func filler(_ n: Int, _ part: String) -> Message {
            let mine = n % 3 == 0
            return Message(author: mine ? "Jason" : n % 3 == 1 ? "Claude" : "Codex", text: mine ? "\(part) question \(n)." : "\(part) answer \(n). " + String(repeating: "It has enough plain words to take a few lines of the room. ", count: 4),
                           state: mine ? "sent" : "completed", createdAt: Date(timeIntervalSinceNow: Double(n - 400) * 60))
        }
        var old = Conversation(); old.projectID = project.id; old.title = "Breakroom (earlier)"; old.archived = true; old.roomMembers = project.participants
        old.messages = (0..<60).map { var m = filler($0, "Condensed"); m.createdAt = Date(timeIntervalSinceNow: Double($0 - 400) * 60 - 86_400); return m }
        var room = Conversation(); room.projectID = project.id; room.title = "Breakroom"; room.recipient = "codex"; room.roomMembers = project.participants; room.archiveRoomID = old.id
        room.messages = (0..<120).map { filler($0, "Recent") }
        var pass = Message(author: "Claude", text: "Passed", state: "completed", createdAt: Date(timeIntervalSinceNow: -3_700)); pass.detail = "Passed"; pass.text = ConversationStore.passedText
        room.messages.append(pass)
        let near = room.messages[112].id, far = room.messages[31].id, condensed = old.messages[10].id, gone = UUID()
        let page = root.appendingPathComponent("page.html"); try Data("<p>Synthetic</p>".utf8).write(to: page)
        let links: [(String, String)] = [("near message", RoomMessageLink.url(room: room.id, message: near)), ("far message", RoomMessageLink.url(room: room.id, message: far)),
                                         ("condensed message", RoomMessageLink.url(room: old.id, message: condensed)), ("deleted message", RoomMessageLink.url(room: room.id, message: gone)),
                                         ("passed message", RoomMessageLink.url(room: room.id, message: pass.id)), ("local page", page.absoluteString)]
        var source = Message(author: "Claude", text: links.map { "See the [\($0.0)](\($0.1)) for that." }.joined(separator: "\n\n"), state: "completed", createdAt: Date(timeIntervalSinceNow: -120))
        source.requestId = UUID().uuidString
        room.messages.append(source)
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room, old], projects: [project], preferences: {
            var p = WorkspacePreferences(); p.reduceMotion = true; p.completionChime = false; p.grok.created = false; p.chimeIn = false; p.readFirst = false; p.openFloor = true; return p
        }())
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        var seats: [String: LinksTransport] = [:], made: [String: [LinksTransport]] = [:]
        let store = ConversationStore(directory: root, transportFactory: { agent, _ in let t = LinksTransport(); seats[agent] = t; made[agent, default: []].append(t); return t }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        SilkwireDefaults.store.set(SiloNavigator.encode(.init(openIDs: [room.id], focusedID: room.id)), forKey: "silo.deck.v1")
        SilkwireDefaults.store.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        AppearanceFollow.shared.applySaved()
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)

        let host = LinksHost(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
        host.appearance = NSAppearance(named: .darkAqua); host.frame = NSRect(x: 0, y: 0, width: 1180, height: 900)
        let window = LinksWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host; window.orderFront(nil); window.makeKey(); window.becomeKey(); window.key = true
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func pump(_ seconds: Double) {
            let end = Date().addingTimeInterval(seconds)
            repeat {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.005), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            } while Date() < end
        }
        func wait(_ label: String, seconds: Double = 40, _ done: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !done() { guard Date() < deadline else { throw nativeFailure("Timed out: \(label). Status: \(store.status)") }; pump(0.02) }
        }
        var statuses: [String] = []
        let watching = store.$status.sink { if statuses.last != $0 { statuses.append($0) } }
        defer { watching.cancel() }
        pump(0.8)
        check(window.frame.maxX < 0 || window.frame.maxY < 0, "the window stayed offscreen")
        store.connect()
        try wait("connected") { !store.connecting && ["eve", "codex"].allSatisfy { store.seats[$0]?.state == "connected" } }
        pump(0.5)

        // MARK: What's on screen, and real clicks
        func children(_ node: NSObject) -> [NSObject] { node.responds(to: NSSelectorFromString("accessibilityChildren")) ? (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : [] }
        func text(_ node: NSObject, _ key: String) -> String { node.responds(to: NSSelectorFromString(key)) ? (node.value(forKey: key) as? String) ?? "" : "" }
        func everything(_ visit: (NSObject) -> Bool) {
            for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) }
            func walk(_ node: NSObject, _ depth: Int) -> Bool { guard depth < 80 else { return true }; if !visit(node) { return false }; for child in children(node) where !walk(child, depth + 1) { return false }; return true }
            _ = walk(host, 0)
        }
        /// Where a link is drawn. VoiceOver gives the link's text and its order in the message, but its
        /// frames drift in a long message (up to 27 points here), so its
        /// place is found in the window's own picture: the nth run of rows in the link colour.
        /// (Every link in this file is on a line of its own.)
        func link(_ title: String) -> NSRect? {
            var found: (frame: NSRect, order: Int, of: Int, area: NSRect)?
            everything { node in
                guard String(describing: type(of: node)).contains("TextInteractionView"), found == nil else { return true }
                var links: [(String, NSRect)] = []
                @MainActor func gather(_ n: NSObject) { if text(n, "accessibilityRole") == "AXLink", let f = (n.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue { links.append((text(n, "accessibilityLabel"), window.convertFromScreen(f))) }; for c in children(n) { gather(c) } }
                gather(node)
                // In reading order: the place of each link's words in the text (their frames drift).
                let whole = text(node, "accessibilityValue") as NSString
                links.sort { whole.range(of: $0.0).location < whole.range(of: $1.0).location }
                if let n = links.firstIndex(where: { $0.0 == title }), let view = node as? NSView { found = (links[n].1, n, links.count, view.convert(view.bounds, to: nil)) }
                return true
            }
            guard let found, let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { print("    VoiceOver lists no link “\(title)”"); return nil }
            host.cacheDisplay(in: host.bounds, to: rep)
            let scale = CGFloat(rep.pixelsHigh) / host.bounds.height
            var bands: [(top: Int, bottom: Int)] = []
            let top = max(0, Int((host.bounds.height - found.area.maxY) * scale)), bottom = min(rep.pixelsHigh - 1, Int((host.bounds.height - found.area.minY) * scale))
            guard top < bottom else { return nil }
            func orangeAt(_ x: Int, _ y: Int) -> Bool {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return c.redComponent > 0.8 && c.greenComponent > 0.45 && c.greenComponent < 0.8 && c.blueComponent < 0.4
            }
            for y in top...bottom {
                let lit = stride(from: Int(found.area.minX * scale), to: Int(found.area.maxX * scale), by: 1).contains { orangeAt($0, y) }
                if lit { if let last = bands.last, y - last.bottom <= Int(6 * scale) { bands[bands.count - 1].bottom = y } else { bands.append((y, y)) } }
            }
            // Links scrolled off the top aren't in the picture: count from the last one then.
            let index = bands.count < found.of ? bands.count - (found.of - found.order) : found.order
            guard bands.indices.contains(index) else { print("    link “\(title)”: \(found.order) of \(found.of), lines seen \(bands)"); return nil }
            let band = bands[index], mid = host.bounds.height - CGFloat(band.top + band.bottom) / 2 / scale
            let orange = stride(from: Int(found.area.minX * scale), to: Int(found.area.maxX * scale), by: 1).filter { orangeAt($0, (band.top + band.bottom) / 2) }
            guard let left = orange.first, let right = orange.last else { return nil }
            return NSRect(x: CGFloat(left) / scale, y: mid - 8, width: CGFloat(right - left) / scale, height: 16)
        }
        func says(_ words: String) -> String? {
            var found: String?
            everything { node in
                for key in ["accessibilityLabel", "accessibilityValue"] { let value = text(node, key); if value.contains(words) { found = value; return false } }
                return true
            }
            return found
        }
        var number = 100
        func click(_ place: NSPoint, settle: Double) {
            window.pointer = place
            func event(_ type: NSEvent.EventType) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                   eventNumber: number, clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0)
            }
            number += 1
            if let move = event(.mouseMoved) { NSApp.postEvent(move, atStart: false) }; pump(0.08)
            if let down = event(.leftMouseDown) { NSApp.postEvent(down, atStart: false) }; pump(0.05)
            if let up = event(.leftMouseUp) { NSApp.postEvent(up, atStart: false) }; pump(settle)
        }
        func transcript() -> NSScrollView? {
            // The room's own words: not the strip the rooms sit in, which is a scroll view around it.
            func search(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(search) }
            return search(host).filter { $0.bounds.width > 350 && $0.bounds.height > 300 && !($0.documentView is NSTextView) && ($0.documentView?.frame.height ?? 0) > $0.bounds.height + 40 }
                .min { $0.bounds.height * $0.bounds.width < $1.bounds.height * $1.bounds.width }
        }
        func ui(_ id: UUID) -> RoomUI? { RoomUIBook.mounted?.ui(id) }
        func clickLink(_ title: String, settle: Double = 1.4) -> Bool {
            guard let frame = link(title) else { print("    no link “\(title)” on screen"); return false }
            let spot = NSPoint(x: frame.midX, y: frame.midY), jumps = store.messageJump?.serial ?? 0
            let hit = host.superview.flatMap { $0.hitTest($0.convert(spot, from: nil)) }.map { String(describing: type(of: $0)) } ?? "nothing"
            click(spot, settle: settle)
            print("    clicked “\(title)” at \(Int(spot.x)),\(Int(spot.y)) on \(hit); the room was asked to jump: \((store.messageJump?.serial ?? 0) > jumps)")
            return true
        }
        /// The message is on screen: a good part of it inside the room's visible area.
        func onScreen(_ id: UUID, in room: UUID) -> Bool {
            guard let box = ui(room)?.rowFrames, let frame = box.frames[id], frame.height > 1 else { return false }
            return frame.midY > 0 && frame.midY < box.viewport || frame.minY <= box.viewport * 0.3 && frame.maxY >= box.viewport * 0.7
        }
        var shot = 0
        func picture(_ label: String) {
            guard let shots, let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true); shot += 1
            let file = String(format: "links-%02d-%@.png", shot, label)
            try? rep.representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent(file)); print("SHOT " + file)
        }
        func latest(_ id: UUID) {
            for label in ["Back to recent ↓", "Latest ↓"] {
                var frame: NSRect?
                everything { node in if text(node, "accessibilityLabel") == label, let f = (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue, f.width > 0 { frame = window.convertFromScreen(f); return false }; return true }
                if let frame { click(NSPoint(x: frame.midX, y: frame.midY), settle: 1.0); return }
            }
        }
        func report(_ id: UUID, _ message: UUID) -> String {
            guard let ui = ui(id) else { return "room not on screen" }
            let frame = ui.rowFrames.frames[message].map { String(format: "row %.0f…%.0f of %.0f", $0.minY, $0.maxY, ui.rowFrames.viewport) } ?? "no row"
            return "\(frame), outlined \(ui.linkTarget == message)"
        }

        // MARK: Quiet room
        picture("start")
        check(clickLink("near message") && onScreen(near, in: room.id) && ui(room.id)?.linkTarget == near, "a link to a recent message lands on it and outlines it (\(report(room.id, near)))")
        picture("near"); latest(room.id)
        check(clickLink("far message") && onScreen(far, in: room.id) && ui(room.id)?.linkTarget == far, "a link to a message 90 rows back lands on it and outlines it (\(report(room.id, far)))")
        picture("far"); latest(room.id)

        // MARK: A target the room doesn't draw, or doesn't have
        statuses = []
        _ = clickLink("deleted message")
        check(says("Can’t show that message") != nil, "a link to a message that's gone says why beside the link (the status line said: \(statuses))")
        picture("deleted"); latest(room.id)
        print("    the Pass is in the room: \(store.conversation.messages.contains { $0.id == pass.id })")
        _ = clickLink("passed message")
        check(says("Can’t show that message") != nil, "a link to a message the room doesn't show (a Pass) says why beside the link (\(report(room.id, pass.id)))")
        picture("passed"); latest(room.id)

        // MARK: The reader scrolls while the jump is on its way
        if clickLink("far message", settle: 0.0) {
            ui(room.id)?.userScrolledBack()
            pump(1.4)
            let landed = onScreen(far, in: room.id)
            check(landed || says("Can’t show that message") != nil, "a jump stopped by the reader's own scroll says so beside the link (\(report(room.id, far)))")
        } else { check(false, "the far link was on screen to click") }
        latest(room.id); pump(0.4)

        // MARK: A file
        LinksNoOpen.opened = []
        picture("before-file")
        let file = clickLink("local page", settle: 1.0)
        check(file || says("Can’t open") != nil, "a link to a file can be clicked")
        check(LinksNoOpen.opened.isEmpty, "no file is handed to the Mac (\(LinksNoOpen.opened))")

        // MARK: Condensed history
        let source2 = clickLink("condensed message", settle: 2.0)
        check(source2 && store.conversation.id == old.id && onScreen(condensed, in: old.id) && ui(old.id)?.linkTarget == condensed,
              "a link into the condensed part opens it, lands and outlines (clicked \(source2); \(report(old.id, condensed)); status “\(store.status.prefix(80))”)")
        picture("condensed")
        _ = store.selectConversation(room.id); pump(1.2)

        // MARK: While teammates reply
        func ask(_ who: String, _ words: String) throws -> String {
            store.conversation.recipient = who; store.conversation.draft = words
            guard store.canSend else { throw nativeFailure("can't send: \(store.status)") }
            store.send()
            guard let id = store.conversation.messages.last(where: { $0.author == "Jason" && $0.text == words })?.requestId else { throw nativeFailure("no request") }
            return id
        }
        func reply(_ request: String, _ author: String) -> Message? { store.conversation.messages.first { $0.requestId == request && $0.author == author } }
        let r1 = try ask("eve", "Eve, a long one."), r2 = try ask("codex", "Codex, another one.")
        // A teammate may have more than one session; the one holding the message answers it.
        func holder(_ agent: String, _ request: String) -> LinksTransport? { made[agent]?.first { $0.prompts.contains { $0.request == request.lowercased() } } }
        try wait("both have work") { holder("eve", r1) != nil && holder("codex", r2) != nil }
        guard let eve = holder("eve", r1), let codex = holder("codex", r2) else { throw nativeFailure("no seats") }
        codex.say("Let me look first. "); pump(0.6)
        codex.say("Meanwhile, see the [target while replying](\(RoomMessageLink.url(room: room.id, message: far))).\n\n"); pump(0.6)
        let ok = clickLink("target while replying", settle: 0.2)
        var moved = 0.0, landedAt: CGFloat?
        for n in 0..<40 {
            codex.say("More words arrive, number \(n), while the linked message is being read. "); pump(0.05)
            if let y = ui(room.id)?.rowFrames.frames[far]?.minY, n > 16 { if let was = landedAt { moved = max(moved, abs(Double(y - was))) } else { landedAt = y } }
        }
        check(ok && onScreen(far, in: room.id) && ui(room.id)?.linkTarget == far, "a link clicked while Codex is replying lands and outlines (\(report(room.id, far)))")
        check(landedAt != nil && moved < 1, String(format: "…and the linked message stays put while more words arrive (moved %.1f points)", moved))
        picture("while-replying"); latest(room.id)

        // Jason's click: the target is the reply that had gone missing.
        guard let eveID = reply(r1, names["eve"]!)?.id else { throw nativeFailure("no Eve row") }
        eve.say(String(repeating: "Eve's whole answer, kept in the library. ", count: 40)); eve.end()
        try wait("Eve's reply is saved") { reply(r1, names["eve"]!)?.state == "completed" }
        codex.say("\n\nThat is in [Eve's reply](\(RoomMessageLink.url(room: room.id, message: eveID)))."); pump(0.8)
        // Codex's message starts above Eve's reply by now: scroll back until its link is on screen.
        for _ in 0..<12 where link("Eve's reply") == nil {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 120, wheel2: 0, wheel3: 0), let event = NSEvent(cgEvent: cg), let scroll = transcript() else { break }
            ScrollIntentObserver.Coordinator.deliverForAgentTest(LinksWheel(event, at: scroll.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)), window: window)
            let clip = scroll.contentView
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: max(0, clip.bounds.origin.y + (clip.isFlipped ? -120 : 120)))); scroll.reflectScrolledClipView(clip); pump(0.2)
        }
        check(clickLink("Eve's reply") && onScreen(eveID, in: room.id) && ui(room.id)?.linkTarget == eveID, "a link to Eve's finished reply lands on it while Codex is still writing (\(report(room.id, eveID)); saved state \(reply(r1, names["eve"]!)?.state ?? "?"), \(reply(r1, names["eve"]!)?.text.count ?? 0) characters)")
        picture("eves-reply"); codex.end()
        try wait("the room settles") { !store.busy }
        _ = r2; latest(room.id); pump(0.5)

        print("MessageLinksReproTests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
