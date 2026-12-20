import AppKit
import SwiftUI
import Foundation

// Beta 16 must-fix, item 1: the reproduction. Two replies to two different messages stream at once
// in one real (offscreen) room window, with the sizes, order and times of Dec 18: Eve's first
// Forge save is refused and retried, then Eve's 3,864 characters stream for 16 seconds; ten
// seconds in, Codex starts on a newer message. The room, the store, the save and its refusal are
// the app's own; only the teammates' words come from this file. Synthetic library, no provider.
//
// Both replies are tracked by message ID from first word to last and again on redisplay, every
// sample: the words the library holds, and whether the window draws a row for that message.
// Nothing here calls the display rules; it reads what the window laid out (the room's own
// measured row frames).
//
// SILKWIRE_REPLIES_SHOTS=<folder> also saves pictures of the window as it runs.

@MainActor final class RepliesTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    var prompts: [(request: String, text: String)] = []
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-\(agent)-" + UUID().uuidString, started: false); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { prompts.append((requestID.lowercased(), text)) }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
    func say(_ text: String) { eventHandler?(.delta(text)) }
    func end() { eventHandler?(.finished(status: "completed", message: nil)) }
    /// A whole answer at once (a tool request).
    func answer(_ text: String) { say(text); end() }
}

struct RepliesScenario {
    var key: String
    var title: String
    /// Eve's first save is refused (a wrong revision), then retried.
    var rejectFirst = true
    /// Codex shows a line, then uses a tool (which clears it), before Eve speaks.
    var codexLineFirst = false
    /// Short exchanges with Claude between Codex's line and Eve's reply (two rows each).
    var exchangesBetween = 0
    /// When Codex's answer starts, in seconds after Eve's first word; nil = only after Eve is done.
    var codexStart: Double? = 10
    var codexSeconds: Double = 12
    var codexCharacters = 2400
    /// Seconds into Eve's reply at which the reader scrolls up a little; nil = follows to the end.
    var scrollAt: Double? = nil
}

@main struct RepliesStayReproTests {
    static func words(_ tag: String, _ count: Int) -> String {
        var out = "", n = 1
        while out.count < count { out += "\(tag) sentence \(n) carries enough plain words to fill a line of the room. "; if n % 4 == 0 { out += "\n\n" }; n += 1 }
        return String(out.prefix(count - 1)) + "."
    }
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
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_REPLIES_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let scenarios: [RepliesScenario] = [
            .init(key: "rejected", title: "save refused then retried, Codex overlaps, Eve finishes first"),
            .init(key: "rejected-codex-first", title: "save refused then retried, Codex overlaps and finishes first", codexStart: 8, codexSeconds: 3, codexCharacters: 600),
            .init(key: "accepted", title: "control: save succeeds the first time, Codex overlaps", rejectFirst: false),
            .init(key: "no-overlap", title: "control: no overlap (Codex starts after Eve is done)", codexStart: nil, codexSeconds: 4, codexCharacters: 800),
            .init(key: "codex-line-first", title: "save refused then retried; Codex had shown a line and gone to a tool before Eve spoke", codexLineFirst: true),
            .init(key: "codex-line-first-accepted", title: "save succeeds first time; Codex had shown a line and gone to a tool before Eve spoke", rejectFirst: false, codexLineFirst: true),
            .init(key: "codex-line-busy-room", title: "save refused then retried; Codex had shown a line and gone to a tool, then 13 short exchanges before Eve spoke", codexLineFirst: true, exchangesBetween: 13),
            .init(key: "codex-line-busy-room-accepted", title: "the same with the save taken the first time", rejectFirst: false, codexLineFirst: true, exchangesBetween: 13),
            .init(key: "reader-scrolled", title: "save refused then retried, Codex overlaps, the reader scrolls up during Eve's reply", scrollAt: 5),
        ]
        for scenario in scenarios where only.map({ $0.contains(scenario.key) }) ?? true { try run(scenario, shots: shots, check: check) }
        print("RepliesStayReproTests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }

    @MainActor static func run(_ scenario: RepliesScenario, shots: URL?, check: (Bool, String) -> Void) throws {
        print("\n== \(scenario.key): \(scenario.title)")
        let root = SilkwireTemporary.directory.appendingPathComponent("replies-stay-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
        var room = Conversation(); room.projectID = project.id; room.title = "Breakroom"; room.recipient = "eve"; room.roomMembers = project.participants
        for index in 0..<34 {
            let mine = index % 3 == 0
            room.messages.append(Message(author: mine ? "Jason" : index % 3 == 1 ? "Claude" : "Codex", text: mine ? "Earlier question \(index)." : words("Earlier \(index)", 420),
                                         state: mine ? "sent" : "completed", createdAt: Date(timeIntervalSinceNow: Double(index - 200) * 60)))
        }
        var other = Conversation(); other.projectID = project.id; other.title = "Quiet room"; other.roomMembers = project.participants
        other.messages = [Message(author: "Jason", text: "Nothing here.", state: "sent", createdAt: Date(timeIntervalSinceNow: -90_000))]
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room, other], projects: [project], preferences: {
            var p = WorkspacePreferences(); p.reduceMotion = true; p.completionChime = false; p.grok.created = false; p.chimeIn = false; p.readFirst = false; p.openFloor = true; return p
        }())
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        var seats: [String: RepliesTransport] = [:], claudes: [RepliesTransport] = []
        let store = ConversationStore(directory: root, transportFactory: { agent, _ in let t = RepliesTransport(agent); seats[agent] = t; if agent == "claude" { claudes.append(t) }; return t }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        let defaults = SilkwireDefaults.store
        defaults.set(SiloNavigator.encode(.init(openIDs: [room.id], focusedID: room.id)), forKey: "silo.deck.v1")
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        AppearanceFollow.shared.applySaved()
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)

        let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
        host.appearance = NSAppearance(named: .darkAqua); host.frame = NSRect(x: 0, y: 0, width: 1180, height: 900)
        let window = NSWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        var onTick: (() -> Void)?
        func pump(_ seconds: Double) {
            let end = Date().addingTimeInterval(seconds)
            repeat {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.005), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                window.contentView?.layoutSubtreeIfNeeded()
                onTick?()
            } while Date() < end
        }
        func wait(_ label: String, seconds: Double = 40, _ done: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !done() { guard Date() < deadline else { throw nativeFailure("Timed out: \(label). Status: \(store.status)") }; pump(0.02) }
        }
        pump(0.6)
        check(window.frame.maxX < 0 || window.frame.maxY < 0, "\(scenario.key): the window stayed offscreen")
        store.connect()
        try wait("connected") { !store.connecting && ["eve", "codex"].allSatisfy { store.seats[$0]?.state == "connected" } }
        guard let eve = seats["eve"], let codex = seats["codex"], let ui = RoomUIBook.mounted?.ui(room.id) else { throw nativeFailure("fixture room did not mount") }
        pump(0.4)

        // Two messages to two teammates: Eve works on the first when the second goes to Codex.
        func ask(_ who: String, _ text: String) throws -> String {
            store.conversation.recipient = who; store.conversation.draft = text
            guard store.canSend else { throw nativeFailure("can't send: \(store.status)") }
            store.send()
            guard let id = store.conversation.messages.last(where: { $0.author == "Jason" && $0.text == text })?.requestId else { throw nativeFailure("no request") }
            return id
        }
        let first = try ask("eve", "Eve, save the idea we discussed and tell me what it covers.")
        try wait("eve has the first message") { eve.prompts.count == 1 }
        let second = try ask("codex", "Codex, a newer question while Eve works.")
        try wait("codex has the second message") { codex.prompts.count == 1 }
        func reply(_ request: String, _ author: String) -> Message? { store.conversation.messages.first { $0.requestId == request && $0.author == author } }
        guard let eveName = names["eve"], let eveID = reply(first, eveName)?.id, let codexID = reply(second, "Codex")?.id else { throw nativeFailure("no reply rows") }

        // What the library holds and what the window draws, sampled on every turn of the run loop.
        struct Track { var firstWord: Double?; var gone: [(from: Double, to: Double, characters: Int)] = []; var since: Double?; var shown = false }
        var tracks = [eveID: Track(), codexID: Track()]
        let started = Date()
        func now() -> Double { Date().timeIntervalSince(started) }
        func drawn(_ id: UUID) -> Bool { (ui.rowFrames.frames[id]?.height ?? 0) > 1 }
        func name(_ id: UUID) -> String { id == eveID ? "Eve" : "Codex" }
        onTick = {
            for id in [eveID, codexID] {
                guard let message = store.conversation.messages.first(where: { $0.id == id }), !message.text.isEmpty else { continue }
                var track = tracks[id]!
                if track.firstWord == nil { track.firstWord = now() }
                if drawn(id) {
                    if let since = track.since { if now() - since > 0.25 { track.gone.append((since, now(), message.text.count)) }; track.since = nil }
                    if !track.shown { track.shown = true; print(String(format: "    %6.2fs %@ is on the page (%d characters saved)", now(), name(id), message.text.count)) }
                } else {
                    if track.since == nil { track.since = now() }
                    if track.shown { track.shown = false; print(String(format: "    %6.2fs %@ HAS NO ROW: %d characters saved, state %@", now(), name(id), message.text.count, message.state)) }
                }
                tracks[id] = track
            }
        }
        var shot = 0
        func picture(_ label: String) {
            guard let shots, let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
            shot += 1
            let file = String(format: "%@-%02d-%@.png", scenario.key, shot, label)
            try? rep.representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent(file)); print("SHOT " + file)
        }

        if scenario.codexLineFirst {
            // A line of prose, on the page long enough to read, then a Workbench request in the same answer.
            codex.say("Let me look at the code before I answer.\n\n")
            try wait("codex's line is on the page") { drawn(codexID) }
            pump(0.3)
            codex.answer("<<WORK_PROJECT {\"action\":\"list\",\"path\":\"\"}>>")
            try wait("codex is told about its tool") { codex.prompts.count == 2 }
            check(reply(second, "Codex")?.state == "streaming", "\(scenario.key): Codex is still on its message after the tool")
        }
        for n in 0..<scenario.exchangesBetween {
            let id = try ask("claude", "Quick one \(n) for Claude.")
            // Claude may be given a fresh session between messages; the one holding this message answers it.
            func holder() -> RepliesTransport? { claudes.first { $0.prompts.contains { $0.request == id.lowercased() } } }
            try wait("claude has quick one \(n)") { holder() != nil }
            holder()?.answer("Quick answer \(n).")
            try wait("claude answered \(n)") { reply(id, names["claude"]!)?.state == "completed" && !store.isWorking("claude") }
            pump(0.1)
        }
        if scenario.codexLineFirst || scenario.exchangesBetween > 0 {
            // Only the reply itself is tracked from here: the line the tool cleared is not a reply yet.
            tracks = [eveID: Track(), codexID: Track()]
            let all = store.conversation.messages
            print("    Codex's empty row is \(all.count - 1 - (all.firstIndex { $0.id == codexID } ?? 0)) rows from the newest (\(reply(second, "Codex")?.text.count ?? -1) characters, \(reply(second, "Codex")?.state ?? "?"))")
        }
        // Eve's save, through the room's own Forge request: refused for a stale revision, then taken.
        func save(_ revision: Int) throws -> String {
            "<<READ_PROJECT " + (try nativeJSON(["action": "feature_update", "featureMutation": ["expectedRevision": revision, "reason": "Saved from the room",
                "item": ["id": "", "title": "Replies stay", "description": "Every reply stays visible.", "acceptanceCriteria": ["A reply never vanishes."]] as [String: Any]] as [String: Any]] as [String: Any])) + ">>"
        }
        if scenario.rejectFirst {
            eve.answer(try save(7))
            try wait("eve is told the save was refused") { eve.prompts.count == 2 }
            print("    first save: " + (eve.prompts[1].text.range(of: "\"error\":").map { String(eve.prompts[1].text[$0.lowerBound...].prefix(220)) } ?? "no error returned"))
            check(eve.prompts[1].text.contains("\"error\":"), "\(scenario.key): the first save was refused")
        }
        let before = eve.prompts.count
        eve.answer(try save(0))
        try wait("eve is told the save went in") { eve.prompts.count == before + 1 }
        let saved = store.featuresService(project: project.id, room: room.id).flatMap { try? $0.read() }?.items.count
        check(saved == 1, "\(scenario.key): the card was saved once (\(saved.map(String.init) ?? "unreadable"))")

        // The overlap.
        let eveWords = words("Eve", 3864), codexWords = words("Codex", scenario.codexCharacters)
        let go = Date()
        func clock() -> Double { Date().timeIntervalSince(go) }
        var eveSent = 0, codexSent = 0, eveDone = false, codexDone = false, scrolled = false, codexBegan: Double?, nextShot = 1.0
        let eveStream = 16.0
        var place: CGFloat?, drifted = 0.0
        func part(_ text: String, _ from: Int, _ to: Int) -> String { String(text.dropFirst(from).prefix(to - from)) }
        while !(eveDone && codexDone) {
            let t = clock()
            if !eveDone {
                let upTo = min(eveWords.count, Int(Double(eveWords.count) * t / eveStream) + 4)
                if upTo > eveSent { eve.say(part(eveWords, eveSent, upTo)); eveSent = upTo }
                if eveSent == eveWords.count { eve.end(); eveDone = true; print(String(format: "    %6.2fs Eve finishes", now())) }
            }
            if codexBegan == nil, scenario.codexStart.map({ t >= $0 }) ?? (eveDone && reply(first, eveName)?.state == "completed") { codexBegan = t; print(String(format: "    %6.2fs Codex starts its answer", now())) }
            if let began = codexBegan, !codexDone {
                let upTo = min(codexWords.count, Int(Double(codexWords.count) * (t - began) / scenario.codexSeconds) + 4)
                if upTo > codexSent { codex.say(part(codexWords, codexSent, upTo)); codexSent = upTo }
                if codexSent == codexWords.count { codex.end(); codexDone = true; print(String(format: "    %6.2fs Codex finishes", now())) }
            }
            if let at = scenario.scrollAt, !scrolled, t >= at { scrolled = true; let was = ui.rowFrames.frames[eveID]?.minY; wheel(160); pump(0.3); place = ui.rowFrames.frames[eveID]?.minY; check((place ?? 0) > (was ?? 0) + 100, "\(scenario.key): the wheel moved the room back") }
            if let place, let y = ui.rowFrames.frames[eveID]?.minY { drifted = max(drifted, abs(Double(y - place))) }
            if t >= nextShot { picture(String(format: "t%02.0f", t)); nextShot += 3 }
            pump(0.05)
        }
        func wheel(_ points: Int32) {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: points, wheel2: 0, wheel3: 0), let scroll = transcriptScroll(), let event = NSEvent(cgEvent: cg) else { check(false, "\(scenario.key): the room's scroll view was found"); return }
            let centre = scroll.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)
            // A made-up wheel event carries no window; hand it over as the app's own test driver does.
            let placed = RepliesWheel(event, at: centre)
            ScrollIntentObserver.Coordinator.deliverForAgentTest(placed, window: window)
            let clip = scroll.contentView
            let up: CGFloat = clip.isFlipped ? -CGFloat(points) : CGFloat(points)
            clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: NSPoint(x: clip.bounds.origin.x, y: clip.bounds.origin.y + up), size: clip.bounds.size)).origin); scroll.reflectScrolledClipView(clip)
            pump(0.05)
        }
        func transcriptScroll() -> NSScrollView? {
            // The room's own words: not the strip the rooms sit in, which is a scroll view around it.
            func search(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(search) }
            return search(host).filter { $0.bounds.width > 350 && $0.bounds.height > 300 && !($0.documentView is NSTextView) && ($0.documentView?.frame.height ?? 0) > $0.bounds.height + 40 }
                .min { $0.bounds.height * $0.bounds.width < $1.bounds.height * $1.bounds.width }
        }
        try wait("the room settles", seconds: 30) { !store.busy }
        pump(0.8)
        for id in [eveID, codexID] { if let since = tracks[id]!.since { tracks[id]!.gone.append((since, now(), store.conversation.messages.first { $0.id == id }?.text.count ?? 0)) } }
        onTick = nil
        picture("finished")

        if scenario.scrollAt != nil { check(place != nil && drifted < 1, String(format: "%@: new words and a new reply don't move the reader (moved %.1f points)", scenario.key, drifted)) }

        // What the library holds.
        let finalEve = store.conversation.messages.filter { $0.requestId == first && $0.author == eveName }, finalCodex = store.conversation.messages.filter { $0.requestId == second && $0.author == "Codex" }
        check(finalEve.count == 1 && finalEve.first?.id == eveID && finalEve.first?.text == eveWords && finalEve.first?.state == "completed", "\(scenario.key): the library holds Eve's reply whole, once (\(finalEve.first?.text.count ?? 0) characters, \(finalEve.first?.state ?? "gone"))")
        check(finalCodex.count == 1 && finalCodex.first?.id == codexID && (finalCodex.first?.text.hasSuffix(codexWords) ?? false) && finalCodex.first?.state == "completed", "\(scenario.key): the library holds Codex's reply whole, once (\(finalCodex.first?.text.count ?? 0) characters, \(finalCodex.first?.state ?? "gone"))")
        // What the window showed.
        for id in [eveID, codexID] {
            let track = tracks[id]!
            let gaps = track.gone.map { String(format: "%.1f–%.1fs (up to %d characters)", $0.from, $0.to, $0.characters) }.joined(separator: ", ")
            check(track.gone.isEmpty, "\(scenario.key): \(name(id)) is on the page from the first word to the last" + (gaps.isEmpty ? "" : "; missing \(gaps)"))
            check(drawn(id), "\(scenario.key): \(name(id)) is on the page once both are done")
        }
        // Scrolled back later, then the room left and opened again.
        for _ in 0..<40 { wheel(400) }
        pump(0.6)
        check((ui.rowFrames.frames[eveID]?.minY ?? 0) > ui.rowFrames.viewport || (ui.lastDrawn?.newer ?? 0) > 0, "\(scenario.key): the wheel scrolled back past Eve's reply")
        // …and down again, as a reader looking for it does.
        var seen = false
        for _ in 0..<120 where !seen { wheel(-200); if let frame = ui.rowFrames.frames[eveID], frame.height > 1, frame.minY < ui.rowFrames.viewport, frame.maxY > 0 { seen = true } }
        pump(0.3)
        check(seen, "\(scenario.key): scrolling back later still finds Eve's reply")
        picture("scrolled-back")
        check(store.selectConversation(other.id), "\(scenario.key): another room can be opened")
        pump(0.8)
        check(store.selectConversation(room.id), "\(scenario.key): and this one again")
        pump(1.2)
        let fresh = RoomUIBook.mounted?.ui(room.id)
        check([eveID, codexID].allSatisfy { (fresh?.rowFrames.frames[$0]?.height ?? 0) > 1 }, "\(scenario.key): both replies are on the page when the room is opened again")
    }
}

/// A wheel event placed over the transcript (a synthesized one has no window and no place in it).
final class RepliesWheel: NSEvent {
    private let inner: NSEvent, place: NSPoint
    init(_ event: NSEvent, at point: NSPoint) { inner = event; place = point; super.init() }
    required init?(coder: NSCoder) { nil }
    override var type: NSEvent.EventType { .scrollWheel }
    override var scrollingDeltaY: CGFloat { inner.scrollingDeltaY }
    override var locationInWindow: NSPoint { place }
}
