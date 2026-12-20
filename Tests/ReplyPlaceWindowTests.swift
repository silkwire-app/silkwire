import AppKit
import SwiftUI
import Foundation

// Beta 16, reply place: a reply that resumes after a tool takes its place at the end of the room, and
// the reader's place on screen doesn't change when it does. One real (offscreen) room window, posted
// mouse events, wheel turns, a synthetic library, teammates' words from this file. Every place is read
// in points from the room's own measured row frames, on every turn of the run loop: before the reply
// moves, while it is being written, and when it is done.
//
// Disclosed stand-ins: the offscreen window accepts the first click and calls itself key; messages that
// arrive while someone reads are put in the room by the store's own write (a Send would go to the end).
//
// SILKWIRE_REPLIES_SHOTS=<folder> saves pictures. SILKWIRE_REPLIES_ONLY=<key,…> runs some of it.

@MainActor final class PlaceTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [(request: String, text: String)] = []
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-place-" + UUID().uuidString, started: false); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { prompts.append((requestID.lowercased(), text)) }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
    func say(_ text: String) { eventHandler?(.delta(text)) }
    func end() { eventHandler?(.finished(status: "completed", message: nil)) }
    /// A tool request, whole, as this part of the answer.
    func tool() { say("<<WORK_PROJECT {\"action\":\"list\",\"path\":\"\"}>>"); end() }
}
final class PlaceHost<Content: View>: NSHostingView<Content> { override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } }
final class PlaceWindow: NSWindow {
    var key = false, pointer = NSPoint.zero
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var isKeyWindow: Bool { key || super.isKeyWindow }
    override var isMainWindow: Bool { key || super.isMainWindow }
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
}
/// A wheel event placed over the transcript (a synthesized one has no window and no place in it).
final class PlaceWheel: NSEvent {
    private let inner: NSEvent, place: NSPoint
    init(_ event: NSEvent, at point: NSPoint) { inner = event; place = point; super.init() }
    required init?(coder: NSCoder) { nil }
    override var type: NSEvent.EventType { .scrollWheel }
    override var scrollingDeltaY: CGFloat { inner.scrollingDeltaY }
    override var locationInWindow: NSPoint { place }
}

@MainActor final class PlaceStage {
    static let project: Project = { var p = Project(); p.name = "Silkwire"; p.participants = ["eve", "claude", "codex"]; p.autoPlaceholder = false; return p }()
    let root: URL, store: ConversationStore, host: PlaceHost<AnyView>, window: PlaceWindow, roomID: UUID
    var made: [String: [PlaceTransport]] = [:]
    var onTick: (() -> Void)?
    private var number = 100
    var ui: RoomUI { RoomUIBook.mounted!.ui(roomID) }
    var messages: [Message] { store.conversation.messages }

    init(autoScroll: Bool, height: CGFloat = 900, earlier: Int = 34) throws {
        root = SilkwireTemporary.directory.appendingPathComponent("reply-place-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var room = Conversation(); room.projectID = Self.project.id; room.title = "Breakroom"; room.recipient = "codex"; room.roomMembers = Self.project.participants
        for n in 0..<earlier {
            let mine = n % 3 == 0
            room.messages.append(Message(author: mine ? "Jason" : n % 3 == 1 ? "Claude" : "Eve", text: mine ? "Earlier question \(n)." : "Earlier answer \(n). " + String(repeating: "It has enough plain words to take a few lines of the room. ", count: 5),
                                         state: mine ? "sent" : "completed", createdAt: Date(timeIntervalSinceNow: Double(n - 200))))
        }
        roomID = room.id
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [Self.project], preferences: {
            var p = WorkspacePreferences(); p.reduceMotion = true; p.completionChime = false; p.grok.created = false; p.chimeIn = false; p.readFirst = false; p.openFloor = true; p.autoScrollReplies = autoScroll; return p
        }())
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        var take: ((String, PlaceTransport) -> Void)?
        store = ConversationStore(directory: root, transportFactory: { agent, _ in let t = PlaceTransport(); take?(agent, t); return t }, environment: env, workspaceSandbox: env, sqlite: false)
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        SilkwireDefaults.store.set(SiloNavigator.encode(.init(openIDs: [room.id], focusedID: room.id)), forKey: "silo.deck.v1")
        SilkwireDefaults.store.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        AppearanceFollow.shared.applySaved()
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        host = PlaceHost(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
        host.appearance = NSAppearance(named: .darkAqua); host.frame = NSRect(x: 0, y: 0, width: 1180, height: height)
        window = PlaceWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host; window.orderFront(nil); window.makeKey(); window.becomeKey(); window.key = true
        take = { [weak self] agent, transport in self?.made[agent, default: []].append(transport) }
        pump(0.6)
        store.connect()
        try wait("connected") { !store.connecting && ["eve", "claude", "codex"].allSatisfy { store.seats[$0]?.state == "connected" } }
        pump(0.4)
    }
    func close() { onTick = nil; store.shutdown(); window.orderOut(nil); window.contentView = nil; window.close(); try? FileManager.default.removeItem(at: root) }

    func pump(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.004), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.004))
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            onTick?()
        } while Date() < end
    }
    func wait(_ label: String, seconds: Double = 40, _ done: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() { guard Date() < deadline else { throw nativeFailure("Timed out: \(label). Status: \(store.status)") }; pump(0.02) }
    }
    func ask(_ who: String, _ words: String) throws -> (request: String, reply: UUID) {
        store.conversation.recipient = who; store.conversation.draft = words
        guard store.canSend else { throw nativeFailure("can't send: \(store.status)") }
        store.send()
        guard let request = messages.last(where: { $0.author == "Jason" && $0.text == words })?.requestId, let reply = messages.last(where: { $0.requestId == request && $0.author == names[who] })?.id else { throw nativeFailure("no request") }
        try wait("\(who) has “\(words)”") { holder(who, request) != nil }
        return (request, reply)
    }
    func holder(_ agent: String, _ request: String) -> PlaceTransport? { made[agent]?.last { $0.prompts.contains { $0.request == request.lowercased() } } }
    /// A short exchange with Claude: two more rows.
    @discardableResult func exchange(_ n: Int) throws -> UUID {
        let (request, reply) = try ask("claude", "Quick one \(n) for Claude.")
        holder("claude", request)?.say("Quick answer \(n)."); holder("claude", request)?.end()
        try wait("claude answered \(n)") { message(reply)?.state == "completed" && !store.isWorking("claude") }
        return reply
    }
    /// Finished replies arrive while someone reads.
    @discardableResult func arrive(_ count: Int, _ tag: String) -> [UUID] {
        (0..<count).map { n in
            let new = Message(author: n % 2 == 0 ? "Claude" : "Eve", text: "\(tag) \(n): a teammate posts this while someone reads.", state: "completed")
            store.updateConversation(roomID) { $0.messages.append(new) }; pump(0.04); return new.id
        }
    }
    func message(_ id: UUID) -> Message? { messages.first { $0.id == id } }
    func index(_ id: UUID) -> Int { messages.firstIndex { $0.id == id } ?? -1 }
    func fromEnd(_ id: UUID) -> Int { messages.count - 1 - index(id) }
    func y(_ id: UUID) -> CGFloat? { ui.rowFrames.frames[id].flatMap { $0.height > 1 ? $0.minY : nil } }
    func drawn(_ id: UUID) -> Bool { y(id) != nil }
    func onScreen(_ id: UUID) -> Bool { ui.rowFrames.frames[id].map { $0.height > 1 && $0.maxY > 0 && $0.minY < ui.rowFrames.viewport } ?? false }

    var scroll: NSScrollView? {
        // The room's own words: not the strip the rooms sit in, which is a scroll view around it.
        func search(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(search) }
        return search(host).filter { $0.bounds.width > 350 && $0.bounds.height > 300 && !($0.documentView is NSTextView) && ($0.documentView?.frame.height ?? 0) > 100 }
            .min { $0.bounds.height * $0.bounds.width < $1.bounds.height * $1.bounds.width }
    }
    /// A turn of the wheel over the room (positive: back toward older words).
    func wheel(_ points: Int32, settle: Double = 0.06) {
        guard points != 0, let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: points, wheel2: 0, wheel3: 0), let scroll, let event = NSEvent(cgEvent: cg) else { return }
        ScrollIntentObserver.Coordinator.deliverForAgentTest(PlaceWheel(event, at: scroll.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)), window: window)
        let clip = scroll.contentView, to = NSPoint(x: clip.bounds.origin.x, y: clip.bounds.origin.y + (clip.isFlipped ? -CGFloat(points) : CGFloat(points)))
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: to, size: clip.bounds.size)).origin); scroll.reflectScrolledClipView(clip); pump(settle)
    }
    /// Turns the wheel back until the row's top is at `target` points from the top of the room.
    func scrollBack(to id: UUID, at target: CGFloat) {
        for turn in 0..<150 {
            // Older than everything drawn: up to the top, then "Show earlier messages", as a reader does.
            guard let now = y(id) else { wheel(300); if turn % 16 == 15 { press("earlier message") }; continue }
            if now >= target - 1 { break }
            wheel(Int32(min(300, max(1, target - now))))
        }
        pump(0.5)
    }
    func mouse(_ type: NSEvent.EventType, _ place: NSPoint) {
        window.pointer = place
        if type == .leftMouseDown { number += 1 }
        if let event = NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                          eventNumber: number, clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0) { NSApp.postEvent(event, atStart: false) }
    }
    func click(_ place: NSPoint) { mouse(.mouseMoved, place); pump(0.05); mouse(.leftMouseDown, place); pump(0.05); mouse(.leftMouseUp, place); pump(0.2) }
    /// A click on the words of a row (near its top, to the left).
    func click(on id: UUID) {
        guard let scroll, let frame = ui.rowFrames.frames[id] else { return }
        let box = scroll.convert(scroll.bounds, to: nil)
        click(NSPoint(x: box.midX - 200, y: box.maxY - (max(frame.minY, 0) + min(frame.maxY, box.height)) / 2))
    }
    func find(_ label: (String) -> Bool) -> NSRect? {
        for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) }
        func search(_ node: NSObject, _ depth: Int) -> NSRect? {
            guard depth < 80 else { return nil }
            if node.responds(to: NSSelectorFromString("accessibilityLabel")), let text = node.value(forKey: "accessibilityLabel") as? String, label(text),
               let frame = (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue, frame.width > 0, frame.height > 0 { return window.convertFromScreen(frame) }
            for child in node.responds(to: NSSelectorFromString("accessibilityChildren")) ? (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : [] { if let found = search(child, depth + 1) { return found } }
            return nil
        }
        return search(host, 0)
    }
    @discardableResult func press(_ label: String) -> Bool {
        guard let frame = find({ $0.contains(label) }) else { return false }
        click(NSPoint(x: frame.midX, y: frame.midY)); pump(0.6); return true
    }
    func latest() -> Bool { press("Back to recent ↓") || press("Latest ↓") }
    /// Where a link drawn in the link colour is, on a row with only that link.
    func linkSpot(in id: UUID) -> NSPoint? {
        guard let scroll, let frame = ui.rowFrames.frames[id], let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        let box = scroll.convert(scroll.bounds, to: nil), scale = CGFloat(rep.pixelsHigh) / host.bounds.height
        let top = host.bounds.height - box.maxY + max(0, frame.minY), bottom = host.bounds.height - box.maxY + min(box.height, frame.maxY)
        var hits: [(Int, Int)] = []
        // Below the author's line, whose name may be drawn in a warm colour too.
        for py in stride(from: Int((top + 26) * scale), to: Int(bottom * scale), by: 1) {
            for px in stride(from: Int((box.minX + 60) * scale), to: Int((box.maxX - 60) * scale), by: 1) {
                guard let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) else { continue }
                if c.redComponent > 0.8, c.greenComponent > 0.45, c.greenComponent < 0.8, c.blueComponent < 0.4 { hits.append((px, py)) }
            }
        }
        guard let left = hits.map(\.0).min(), let right = hits.map(\.0).max(), let high = hits.map(\.1).min(), let low = hits.map(\.1).max() else { return nil }
        return NSPoint(x: CGFloat(left + right) / 2 / scale, y: host.bounds.height - CGFloat(high + low) / 2 / scale)
    }
    var shots = 0
    /// What is drawn on a patch of the window, read back from its pixels. It owes nothing to the positions
    /// the room records for its rows, which the app itself corrects after a scroll of its own.
    struct Patch { let rect: NSRect; let top: CGFloat; let bytes: [UInt8] }
    /// Where the room's scrolling area starts in the window.
    var areaTop: CGFloat { scroll.map { host.convert($0.bounds, from: $0).minY } ?? 0 }
    /// The patch holding a row's name and first words, clear of its time at the right.
    func patch(of id: UUID) -> Patch? {
        guard let scroll = scroll, let frame = ui.rowFrames.frames[id], frame.height > 1 else { return nil }
        let view = host.convert(scroll.bounds, from: scroll)
        return patch(at: NSRect(x: view.minX + 24, y: view.minY + frame.minY + 8, width: 220, height: min(70, frame.height - 10)))
    }
    func patch(at rect: NSRect) -> Patch? {
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / host.bounds.width
        var bytes: [UInt8] = []
        for y in Int(rect.minY * scale)..<Int(rect.maxY * scale) { for x in Int(rect.minX * scale)..<Int(rect.maxX * scale) {
            guard let c = rep.colorAt(x: x, y: y) else { return nil }
            bytes.append(UInt8(max(0, min(255, (c.redComponent + c.greenComponent + c.blueComponent) / 3 * 255))))
        } }
        return Patch(rect: rect, top: areaTop, bytes: bytes)
    }
    /// Share of the patch's lit pixels (its letters) that are still drawn exactly there in the scrolling
    /// area. The room's header is a little taller without "Replying…"; `areaTop` says by how much.
    func stillDrawn(_ old: Patch?) -> Double {
        guard let old, let new = patch(at: old.rect.offsetBy(dx: 0, dy: areaTop - old.top)), new.bytes.count == old.bytes.count else { return 0 }
        let lit = old.bytes.indices.filter { old.bytes[$0] > 110 || new.bytes[$0] > 110 }
        guard lit.count > 100 else { return 0 }
        return Double(lit.filter { abs(Int(old.bytes[$0]) - Int(new.bytes[$0])) < 40 }.count) / Double(lit.count)
    }
    func picture(_ key: String, _ label: String) {
        guard let folder = ProcessInfo.processInfo.environment["SILKWIRE_REPLIES_SHOTS"], let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        let url = URL(fileURLWithPath: folder, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); shots += 1
        let file = String(format: "place-%@-%02d-%@.png", key, shots, label)
        try? rep.representation(using: .png, properties: [:])?.write(to: url.appendingPathComponent(file)); print("SHOT " + file)
    }
}

@main struct ReplyPlaceWindowTests {
    static func words(_ tag: String, _ count: Int) -> String {
        var out = "", n = 1
        while out.count < count { out += "\(tag) sentence \(n) carries enough plain words to fill a line of the room. "; if n % 4 == 0 { out += "\n\n" }; n += 1 }
        return String(out.prefix(count - 1)) + "."
    }
    enum Target: String { case reply, older, newer }
    enum How: String { case scroll, click }

    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let only = ProcessInfo.processInfo.environment["SILKWIRE_REPLIES_ONLY"].map { Set($0.split(separator: ",").map(String.init)) }
        func wanted(_ key: String) -> Bool { only.map { $0.contains { key.hasPrefix($0) } } ?? true }
        func pt(_ value: CGFloat?) -> String { value.map { String(format: "%.1f", Double($0)) } ?? "no row" }

        /// Codex's opening words, a tool, then short exchanges: Codex's reply is `exchanges` × 2 rows back.
        func paused(_ stage: PlaceStage, opening: String = "Let me look at the code before I answer.", exchanges: Int = 13) throws -> (request: String, reply: UUID, answers: [UUID]) {
            let (request, reply) = try stage.ask("codex", "Codex, a question that needs a tool.")
            stage.holder("codex", request)?.say(opening + "\n\n")
            try stage.wait("the opening words are on the page") { stage.drawn(reply) }
            stage.pump(0.2)
            stage.holder("codex", request)?.tool()
            try stage.wait("Codex is told about its tool") { stage.holder("codex", request)?.prompts.count == 2 }
            return (request, reply, try (0..<exchanges).map { try stage.exchange($0) })
        }
        /// The answer, a few words at a time. Calls `first` once its first words are in the library.
        func answer(_ stage: PlaceStage, _ request: String, _ reply: UUID, _ text: String, seconds: Double = 2.5, first: () -> Void = {}) throws {
            let codex = stage.holder("codex", request)!, before = stage.message(reply)?.text.count ?? 0, start = Date()
            var sent = 0, told = false
            while sent < text.count {
                let upTo = min(text.count, max(sent + 1, Int(Double(text.count) * Date().timeIntervalSince(start) / seconds)))
                codex.say(String(text.dropFirst(sent).prefix(upTo - sent))); sent = upTo
                stage.pump(0.04)
                if !told, (stage.message(reply)?.text.count ?? 0) > before { told = true; first() }
            }
            codex.end()
            try stage.wait("Codex is done") { stage.message(reply)?.state == "completed" }
            stage.pump(0.8)
        }

        // MARK: 3a and 3b
        for auto in [true, false] {
            for target in [Target.reply, .older, .newer] {
                for how in [How.scroll, .click] {
                    let key = "\(target.rawValue)-\(how.rawValue)" + (auto ? "" : "-auto-off")
                    guard wanted(key) else { continue }
                    print("\n== \(key)")
                    let stage = try PlaceStage(autoScroll: auto); defer { stage.close() }
                    let (request, reply, answers) = try paused(stage)
                    // The row being read: the reply itself, one above it, or one below it.
                    let older = stage.messages[stage.index(reply) - 3].id, read = target == .reply ? reply : target == .older ? older : answers[5]
                    stage.scrollBack(to: read, at: how == .scroll ? 6 : 260)
                    if how == .click { stage.click(on: read) }
                    check(stage.ui.followPaused, "\(key): the room stopped following")
                    let before = stage.y(read), back = stage.fromEnd(reply)
                    stage.picture(key, "1-before")
                    let drawn = stage.patch(of: read); var drawnAfter = 0.0
                    var most: CGFloat = 0, gone = 0, after: CGFloat?, missing = 0
                    stage.onTick = {
                        if let y = stage.y(read), let before { most = max(most, abs(y - before)) } else { gone += 1 }
                        if !stage.drawn(reply) && target == .reply { missing += 1 }
                    }
                    let text = words("Codex", 2400)
                    try answer(stage, request, reply, text) { after = stage.y(read); drawnAfter = stage.stillDrawn(drawn); stage.picture(key, "2-after") }
                    stage.onTick = nil
                    let drawnEnd = stage.stillDrawn(drawn)
                    stage.picture(key, "3-finished")
                    let header = stage.areaTop - (drawn?.top ?? 0)
                    print("    header \(pt(header)) points taller at completion")
                    print("    \(back) rows back → \(stage.fromEnd(reply)); the row being read: before \(pt(before)), after \(pt(after)), finished \(pt(stage.y(read)))")
                    check(back >= 26 && stage.index(reply) == stage.messages.count - 1, "\(key): the reply moved to the end (\(back) rows back → \(stage.fromEnd(reply)))")
                    check(before != nil && after != nil && abs(after! - before!) < 1, "\(key): the row being read is in the same place after the move (\(pt(before)) → \(pt(after)) points)")
                    check(gone == 0 && most < 1, "\(key): and never moves until the reply is done (most \(pt(most)) points, off the page \(gone) times)")
                    check(stage.y(read).map { abs($0 - (before ?? .infinity)) < 1 } ?? false, "\(key): and at completion (\(pt(stage.y(read))) points)")
                    check(drawnAfter > 0.95 && drawnEnd > 0.95, String(format: "%@: its name and first words are drawn on the same pixels (%.0f%% after the move, %.0f%% at completion)", key, drawnAfter * 100, drawnEnd * 100))
                    if target == .reply { check(missing == 0 && stage.drawn(reply), "\(key): the reply stays on the page from its first new word to the end and after it") }
                    check(stage.message(reply)?.text.hasPrefix("Let me look at the code before I answer.") == true && stage.message(reply)?.text.hasSuffix(text) == true, "\(key): its opening words and its answer are both whole")
                    check(stage.latest() && stage.drawn(reply), "\(key): Latest shows the reply")
                }
            }
        }

        // MARK: Reading inside a long reply: the line, not just the row
        if wanted("inside") {
            print("\n== inside")
            let stage = try PlaceStage(autoScroll: true); defer { stage.close() }
            let (request, reply, _) = try paused(stage, opening: words("Opening", 3000))
            stage.scrollBack(to: reply, at: -330); stage.pump(0.3)
            let before = stage.y(reply)
            var most: CGFloat = 0
            stage.onTick = { most = max(most, stage.y(reply).map { abs($0 - (before ?? .infinity)) } ?? .infinity) }
            try answer(stage, request, reply, words("Codex", 1200)); stage.onTick = nil
            check((before ?? 0) < -300 && stage.fromEnd(reply) == 0 && most < 1, "inside: the line being read in a long reply keeps its place (top at \(pt(before)), moved \(pt(most)) points)")
        }

        // MARK: The harder places to hold
        /// Holds `read` while Codex's reply resumes and finishes, and says how far it went.
        func held(_ key: String, _ stage: PlaceStage, _ request: String, _ reply: UUID, _ read: UUID, _ what: String) throws {
            let before = stage.y(read), back = stage.fromEnd(reply)
            stage.picture(key, "1-before")
            let drawn = stage.patch(of: read); var drawnAfter = 0.0
            var most: CGFloat = 0
            stage.onTick = { most = max(most, stage.y(read).map { abs($0 - (before ?? .infinity)) } ?? .infinity) }
            try answer(stage, request, reply, words("Codex", 1200)) { drawnAfter = stage.stillDrawn(drawn); stage.picture(key, "2-after") }
            stage.onTick = nil; stage.picture(key, "3-finished")
            let drawnEnd = stage.stillDrawn(drawn)
            check(drawnAfter > 0.95 && drawnEnd > 0.95, String(format: "%@: its name and first words are drawn on the same pixels (%.0f%% after the move, %.0f%% at completion)", key, drawnAfter * 100, drawnEnd * 100))
            check(before != nil && stage.fromEnd(reply) == 0 && most < 1 && stage.ui.followPaused, "\(key): \(what) keeps its place (the reply was \(back) rows back; \(pt(before)) → \(pt(stage.y(read))), most \(pt(most)) points)")
        }
        if wanted("under") {
            print("\n== under")
            // The reply is the first row drawn and the one under it is being read: with the reply gone there
            // is less above that row than it needs to stay where it is.
            let stage = try PlaceStage(autoScroll: true); defer { stage.close() }
            let (request, reply, _) = try paused(stage), next = stage.messages[stage.index(reply) + 1].id
            for _ in 0..<12 { stage.wheel(300) }; stage.click(on: next)
            check(stage.onScreen(reply) && stage.onScreen(next), "under: both are on screen")
            try held("under", stage, request, reply, next, "the row right under the reply")
            check(stage.latest() && stage.ui.shortRoomLead == 0 && abs((stage.ui.transcriptEndY ?? 0) + TranscriptFlow.landingStrip - stage.ui.rowFrames.viewport) < 20, "under: Latest gives the room its usual space back")
        }
        if wanted("far") {
            print("\n== far")
            let stage = try PlaceStage(autoScroll: true); defer { stage.close() }
            let (request, reply, _) = try paused(stage, exchanges: 2); stage.arrive(70, "Passing by")
            stage.scrollBack(to: reply, at: 120); stage.click(on: reply)
            try held("far", stage, request, reply, reply, "a reply more rows back than a reader's room draws")
        }
        if wanted("forward") {
            print("\n== forward")
            let stage = try PlaceStage(autoScroll: true); defer { stage.close() }
            let (request, reply, _) = try paused(stage)
            stage.scrollBack(to: reply, at: 40); stage.wheel(-30, settle: 0.1)
            try held("forward", stage, request, reply, reply, "a reply read just after scrolling down a little")
        }
        if wanted("midnight") {
            print("\n== midnight")
            // The reply's opening words were the first of the day: the next row takes over the day's divider.
            let stage = try PlaceStage(autoScroll: true); defer { stage.close() }
            let (request, reply, _) = try paused(stage)
            stage.store.updateConversation(stage.roomID) { room in
                let at = room.messages.firstIndex { $0.id == reply }!
                for i in room.messages.indices where i < at { room.messages[i].createdAt = room.messages[i].createdAt?.addingTimeInterval(-86_400) }
            }
            stage.pump(0.4)
            let next = stage.messages[stage.index(reply) + 1].id
            stage.scrollBack(to: next, at: 200); stage.click(on: next)
            // The words, not the row: the divider is drawn above them, inside the row.
            func words(_ id: UUID) -> CGFloat? { stage.y(id).map { $0 + (stage.ui.rowFrames.frames[id]!.height) } }
            let before = words(next); var most: CGFloat = 0
            stage.picture("midnight", "1-before")
            stage.onTick = { most = max(most, words(next).map { abs($0 - (before ?? .infinity)) } ?? .infinity) }
            try answer(stage, request, reply, Self.words("Codex", 800)); stage.onTick = nil
            stage.picture("midnight", "3-finished")
            check(before != nil && stage.fromEnd(reply) == 0 && most < 1, "midnight: the words being read stay put when their row takes over the day's divider (most \(pt(most)) points)")
        }

        // MARK: Two tools, others posting between them, one reader
        if wanted("twice") {
            print("\n== twice")
            let stage = try PlaceStage(autoScroll: true); defer { stage.close() }
            let (request, reply, _) = try paused(stage)
            stage.scrollBack(to: reply, at: 200); stage.click(on: reply)
            let before = stage.y(reply)
            var most: CGFloat = 0, moves = 0, followers = stage.messages.suffix(from: stage.index(reply) + 1).map(\.id)
            stage.onTick = {
                most = max(most, stage.y(reply).map { abs($0 - (before ?? .infinity)) } ?? .infinity)
                let now = stage.messages.suffix(from: stage.index(reply) + 1).map(\.id)
                if !followers.isEmpty, !now.contains(followers[0]) { moves += 1 }
                followers = now
            }
            let codex = stage.holder("codex", request)!
            codex.say("First finding. "); stage.pump(0.2); codex.say("It goes on for a while."); stage.pump(0.3)
            check(moves == 1 && stage.fromEnd(reply) == 0, "twice: the first resume moves it once")
            codex.end(); stage.pump(0.1)
            check(stage.message(reply)?.state == "completed", "twice: the reply is done"); _ = codex
            stage.onTick = nil
            // A second reply with two tools and posts between.
            let two = try stage.ask("codex", "Codex, one that needs two tools."), seat = stage.holder("codex", two.request)!
            seat.say("Opening words. "); stage.pump(0.3); seat.tool(); try stage.wait("the first tool is answered") { seat.prompts.filter { $0.request == two.request }.count == 2 }
            stage.arrive(6, "Between one")
            stage.wheel(40); stage.scrollBack(to: two.reply, at: 150); stage.click(on: two.reply)
            let place = stage.y(two.reply); most = 0; moves = 0; followers = stage.messages.suffix(from: stage.index(two.reply) + 1).map(\.id)
            stage.onTick = {
                most = max(most, stage.y(two.reply).map { abs($0 - (place ?? .infinity)) } ?? .infinity)
                let now = stage.messages.suffix(from: stage.index(two.reply) + 1).map(\.id)
                if !followers.isEmpty, !now.contains(followers[0]) { moves += 1 }
                followers = now
            }
            seat.say("Part two. "); stage.pump(0.2); seat.say("More of part two."); stage.pump(0.3)
            check(moves == 1 && stage.fromEnd(two.reply) == 0, "twice: after the first tool it moves once (\(moves))")
            stage.arrive(8, "Between two")
            seat.say("\n\nStill part two, with newer posts below."); stage.pump(0.3)
            check(moves == 1 && stage.fromEnd(two.reply) == 8, "twice: later words don't move it (\(moves), \(stage.fromEnd(two.reply)) rows back)")
            seat.say("\n\n"); seat.tool()
            stage.pump(0.4)
            stage.onTick = nil
            check(most < 1, "twice: the reader of that reply stays with its words through both (moved \(pt(most)) points)")
            stage.picture("twice", "read")
        }

        // MARK: 3c
        for auto in [true] where wanted("following") {
            _ = auto
            print("\n== following")
            let stage = try PlaceStage(autoScroll: true); defer { stage.close() }
            let (request, reply, _) = try paused(stage)
            check(!stage.ui.followPaused, "following: the room follows its newest words")
            func gap() -> CGFloat? { stage.ui.transcriptEndY.map { $0 + TranscriptFlow.landingStrip - stage.ui.rowFrames.viewport } }
            let before = gap()
            // New words are laid out and then followed, so one sample can catch them just below the view.
            var after: CGFloat?, worst: CGFloat = 0, missing = 0, began = false, behind: Date?, longest = 0.0
            stage.onTick = {
                guard began else { return }
                if !stage.onScreen(reply) { missing += 1 }
                let off = abs((gap() ?? .infinity) - (before ?? 0)); worst = max(worst, off)
                if off < 1 { behind = nil } else { if behind == nil { behind = Date() }; longest = max(longest, Date().timeIntervalSince(behind!)) }
            }
            try answer(stage, request, reply, words("Codex", 2400)) { stage.pump(0.1); began = true; after = gap(); stage.picture("following", "2-after") }
            stage.onTick = nil
            stage.picture("following", "3-finished")
            print("    end of the room against the bottom of the view: before \(pt(before)), after \(pt(after)), finished \(pt(gap()))")
            check(stage.fromEnd(reply) == 0 && missing == 0, "following: the reply arrives at the newest words and stays on screen (\(missing) samples without it)")
            check(after != nil && before != nil && abs(after! - before!) < 1 && abs(gap()! - before!) < 1, "following: the room stays at its end after the move and at completion")
            check(longest < 0.25, String(format: "following: it is never behind the newest words for longer than %.2f s (most %.1f points)", longest, Double(worst)))
            check(!stage.ui.followPaused, "following: and still follows")
        }

        // MARK: A reply that never stops for a tool
        for how in [How.scroll, .click] where wanted("steady") {
            let key = "steady-\(how.rawValue)"
            print("\n== \(key)")
            let stage = try PlaceStage(autoScroll: true); defer { stage.close() }
            let (request, reply) = try stage.ask("codex", "Codex, a long one without tools."), codex = stage.holder("codex", request)!
            codex.say(words("Codex", 500)); stage.pump(0.5)
            stage.wheel(60); stage.scrollBack(to: reply, at: how == .scroll ? 4 : 200)
            if how == .click { stage.click(on: reply) }
            let before = stage.y(reply), at = stage.index(reply)
            var most: CGFloat = 0
            stage.onTick = { most = max(most, stage.y(reply).map { abs($0 - (before ?? .infinity)) } ?? .infinity) }
            for n in 0..<27 { stage.arrive(1, "Newer \(n)"); codex.say(" Codex says more, part \(n).") }
            let during = stage.y(reply)
            codex.end(); try stage.wait("Codex is done") { stage.message(reply)?.state == "completed" }; stage.pump(0.8)
            stage.onTick = nil
            check(stage.index(reply) == at && stage.fromEnd(reply) == 27, "\(key): it doesn't move (\(stage.fromEnd(reply)) newer messages below it)")
            check(stage.drawn(reply) && most < 1, "\(key): it stays on the page, in the same place, when it finishes (\(pt(before)) → \(pt(during)) → \(pt(stage.y(reply))) points)")
            check(stage.latest() && !stage.ui.followPaused, "\(key): Latest goes to the newest")
            check(!stage.drawn(reply), "\(key): the newest 25 don't include it")
            for _ in 0..<40 where stage.find({ $0.hasPrefix("Show ") && $0.contains("earlier message") }).map({ $0.maxY > stage.window.contentView!.bounds.height - 60 || $0.minY < 0 }) ?? true { stage.wheel(300) }
            check(stage.press("earlier message") && stage.drawn(reply), "\(key): “Show earlier messages” brings it back")
        }

        // MARK: A link to the moved reply
        if wanted("link") {
            print("\n== link")
            let stage = try PlaceStage(autoScroll: true); defer { stage.close() }
            let (request, reply, _) = try paused(stage)
            let link = Message(author: "Claude", text: "That is in [Codex's reply](\(RoomMessageLink.url(room: stage.roomID, message: reply))).", state: "completed")
            stage.store.updateConversation(stage.roomID) { $0.messages.append(link) }; stage.pump(0.6)
            // Opened before it moves: it is the message being read, wherever on screen it landed.
            if let spot = stage.linkSpot(in: link.id) { stage.click(spot); stage.pump(1.6) } else { check(false, "link: the link is on screen to click") }
            check(stage.onScreen(reply) && stage.ui.linkTarget == reply, "link: a click lands on the reply before it moves (top at \(pt(stage.y(reply))))")
            let before = stage.y(reply)
            var most: CGFloat = 0
            stage.onTick = { most = max(most, stage.y(reply).map { abs($0 - (before ?? .infinity)) } ?? .infinity) }
            try answer(stage, request, reply, words("Codex", 1500)); stage.onTick = nil
            check(stage.fromEnd(reply) == 0 && most < 1, "link: the linked reply moves to the end and the view stays with it (moved \(pt(most)) points)")
            stage.picture("link", "moved")
            check(stage.latest(), "link: back to the newest")
            stage.arrive(6, "After it"); stage.pump(0.3)
            let again = Message(author: "Claude", text: "Again: [Codex's reply](\(RoomMessageLink.url(room: stage.roomID, message: reply))).", state: "completed")
            stage.store.updateConversation(stage.roomID) { $0.messages.append(again) }; stage.pump(0.6)
            if let spot = stage.linkSpot(in: again.id) { stage.click(spot); stage.pump(1.6) } else { check(false, "link: the second link is on screen to click") }
            check(stage.onScreen(reply) && stage.ui.linkTarget == reply, "link: a click lands on the reply after it moved (top at \(pt(stage.y(reply))))")
            stage.picture("link", "landed")
        }

        print("ReplyPlaceWindowTests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
