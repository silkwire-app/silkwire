import AppKit
import SwiftUI
import Foundation

// The row under the chat (Beta 17, pill crowding): Questions, Last read, Back to recent and Latest keep
// their full width on one line, and the replying pill (Ari, the replying teammates' avatars, "+2" for
// those that don't fit) takes only what is left.
//
// The real room window (ConversationView), offscreen, with one to four live rooms side by side and a
// made-up library. Places are read from the window's accessibility frames; how many avatars should fit
// is worked out here from sizes measured on their own, not asked of the app. Frames drawn while things
// change are compared pixel by pixel.
//
// Stand-ins: each room has one reply really under way from a synthetic teammate, which keeps it busy; the
// other five replies are messages put in the room in the same state. Pausing, "Back to recent" and the
// question count are set on the room's own state rather than clicked.
//
// Fuller avatars (the build after Beta 17): the pill is as tall as the buttons, the avatars nearly fill it,
// Ari is slightly bigger than they are and never taller than the pill.
//
// SILKWIRE_PILL_SHOTS=<folder> keeps pictures. SILKWIRE_PILL_ONLY=<part,…> runs some parts.

@MainActor private final class PillTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-pill-" + UUID().uuidString, started: false); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {}
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}
private final class PillHost<Content: View>: NSHostingView<Content> { override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } }
private final class PillWindow: NSWindow {
    var pointer = NSPoint.zero
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
private struct Node { let label: String, id: String, help: String, frame: CGRect }
/// The row of one room, as it is laid out now, left to right.
private struct Row {
    var column: CGRect = .zero
    var pill: Node?
    var buttons: [Node] = []
}

@main struct PillCrowdingTests {
    static let longEve = "Evangelina Montgomery-Fitzgerald of the Night Shift"
    static let longRouter = "Bartholomew Featherstonehaugh-Winterbottom the Third"

    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) } }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let files = FileManager.default, environment = ProcessInfo.processInfo.environment
        let only = environment["SILKWIRE_PILL_ONLY"].map { Set($0.split(separator: ",").map(String.init)) }
        func wanted(_ part: String) -> Bool { only?.contains(part) ?? true }
        let shots = environment["SILKWIRE_PILL_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try files.createDirectory(at: shots, withIntermediateDirectories: true) }
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("pill-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        TeammateAvatarPictures.folderOverride = root.appendingPathComponent("Teammate Avatars", isDirectory: true)
        UserIdentity.invalidate()
        for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) }

        // MARK: A disposable library: four rooms, six teammates, two with long names
        let router = OpenRouterSeat(name: longRouter, job: "Writes", model: "synthetic/model"), second = OpenRouterSeat(name: "Marguerite", job: "Reads", model: "synthetic/model")
        let authors = ["Claude", "Codex", longEve, "Grok", longRouter, "Marguerite"]
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.completionChime = false; preferences.chimeIn = false; preferences.readFirst = false; preferences.openFloor = true
        preferences.grok.created = true; preferences.localOpenClawDisplayName = longEve; preferences.openRouterSeats = [router, second]
        var project = Project(); project.name = "Launch"; project.participants = ["eve", "claude", "codex", "grok"]; project.autoPlaceholder = false
        let rooms: [Conversation] = ["One", "Two", "Three", "Four"].map { title in
            var c = Conversation(); c.projectID = project.id; c.title = title; c.roomMembers = project.participants; c.recipient = "claude"
            c.openRouterMembers = [router, second].map { OpenRouterRoomMember(agent: $0.agent, sharing: .fromNow, cutoff: Date(), addedAt: Date(), approved: nil, earlier: []) }
            for n in 0..<60 {
                let mine = n % 6 == 0
                var m = Message(author: mine ? "Jason" : authors[n % 6 - 1], text: mine ? "Earlier question \(n)." : "Earlier answer \(n). It has enough plain words to take a line or two of the room.",
                                state: mine ? "sent" : "completed", createdAt: Date(timeIntervalSinceNow: Double(n - 200)))
                if n >= 40, !mine { m.ask = JasonAsk(question: "Question \(n)?", choices: ["Yes", "No"], answer: "Yes") }
                c.messages.append(m)
            }
            return c
        }
        var workspace = ConversationWorkspace(activeID: rooms[0].id, conversations: rooms, projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in PillTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        store.setBackgroundRoom(true)
        let defaults = SilkwireDefaults.store, widthKey = "room.width.v1"
        // A picture of his own for one teammate.
        let face = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { r in
            NSColor(srgbRed: 0, green: 0.72, blue: 0.83, alpha: 1).setFill(); r.fill(); NSColor.white.setFill(); NSBezierPath(ovalIn: r.insetBy(dx: 18, dy: 18)).fill(); return true
        }
        let faceFile = root.appendingPathComponent("face.png")
        try NSBitmapImageRep(data: face.tiffRepresentation!)!.representation(using: .png, properties: [:])!.write(to: faceFile)
        try TeammateAvatarPictures.shared.change("codex", from: faceFile)

        // Each new reply arrives ahead of the previous ones in the teammate row.
        // Exercise every prefix that can remain visible before +N and the full spoken list.
        let row = ["eve", "claude", "codex", "grok", router.agent, second.agent]
        let ordered = [longEve, "Claude", "Codex", "Grok", longRouter, "Marguerite"]
        let names = Dictionary(uniqueKeysWithValues: zip(row, ordered))
        var reverse: [Message] = []
        func checkOrder(_ expected: [String]) {
            let actual = RoomReplyingLine.replying(in: reverse, row: row)
            check(actual == expected && (0...expected.count).allSatisfy { actual.prefix($0) == expected.prefix($0) && actual.dropFirst($0) == expected.dropFirst($0) },
                  "visible and overflow order with \(expected.count) replying")
            let label = RoomReplyingLine.spoken(busy: true, replying: actual, stopping: false)
            check(label == (expected.isEmpty ? nil : sentence(expected)), "full hover and VoiceOver order")
        }
        for author in ordered.reversed() {
            reverse.append(Message(author: author, text: "Reply", state: "streaming"))
            checkOrder(Array(ordered.suffix(reverse.count)))
        }
        for i in reverse.indices {
            reverse[i].state = "completed"
            checkOrder(Array(ordered.dropLast(i + 1)))
        }

        check(store.recipientPills == row, "the teammate row holds all six, in order: \(store.recipientPills)")

        // MARK: The window
        var window: PillWindow!, host: PillHost<AnyView>!, onTick: (() -> Void)?
        func pump(_ seconds: Double) {
            let end = Date().addingTimeInterval(seconds)
            repeat {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.004), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.004))
                host?.layoutSubtreeIfNeeded(); window?.displayIfNeeded(); onTick?()
            } while Date() < end
        }
        func wait(_ label: String, _ done: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(40)
            while !done() { guard Date() < deadline else { throw nativeFailure("Timed out: \(label). Status: \(store.status)") }; pump(0.02) }
        }
        func theme(_ choice: ThemeChoice) {
            defaults.set(choice.rawValue, forKey: ThemeChoice.storageKey); AppearanceFollow.shared.applySaved()
            let look = NSAppearance(named: choice == .parchment ? .aqua : .darkAqua)
            NSApplication.shared.appearance = look; host?.appearance = look; window?.appearance = look
        }
        func mount(_ count: Int, width: CGFloat, theme choice: ThemeChoice = .midnight, height: CGFloat = 1000) throws {
            if window != nil { window.orderOut(nil); window.contentView = nil; window.close(); window = nil; host = nil; pump(0.2) }
            defaults.set(Double(width), forKey: widthKey)
            defaults.set(SiloNavigator.encode(.init(openIDs: rooms.prefix(count).map(\.id), focusedID: rooms[0].id)), forKey: "silo.deck.v1")
            theme(choice)
            host = PillHost(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, choice == .parchment ? .light : .dark)))
            host.appearance = NSApplication.shared.appearance
            host.frame = NSRect(x: 0, y: 0, width: 400 + CGFloat(count) * (max(width, 520) + 14), height: height)
            window = PillWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = host.appearance; window.contentView = host; window.orderFront(nil)
            window.makeKey(); window.becomeKey()
            pump(1)
            guard window.frame.maxX < 0 || window.frame.maxY < 0 else { throw nativeFailure("the window is not offscreen") }
        }
        func ui(_ n: Int) -> RoomUI { RoomUIBook.mounted!.ui(rooms[n].id) }
        func messages(_ n: Int) -> [Message] { store.savedConversation(rooms[n].id)?.messages ?? [] }

        // MARK: Reading the row
        func nodes() -> [Node] {
            var found: [Node] = []
            func text(_ node: NSObject, _ key: String) -> String { node.responds(to: NSSelectorFromString(key)) ? (node.value(forKey: key) as? String) ?? "" : "" }
            func walk(_ node: NSObject, _ depth: Int) {
                guard depth < 80 else { return }
                let label = text(node, "accessibilityLabel"), id = text(node, "accessibilityIdentifier")
                if id == "room.column.replying" || id == "room.questions" || label.hasPrefix("Last read ") || label == "Latest ↓" || label == "Back to recent ↓" || label == "Resize chat column",
                   let f = (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue, f.width > 0 {
                    let r = window.convertFromScreen(f)
                    found.append(Node(label: label, id: id, help: Self.tooltip(in: host, at: CGPoint(x: r.midX, y: host.bounds.height - r.midY)) ?? "", frame: CGRect(x: r.minX, y: host.bounds.height - r.maxY, width: r.width, height: r.height)))
                    return
                }
                for child in node.responds(to: NSSelectorFromString("accessibilityChildren")) ? (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : [] { walk(child, depth + 1) }
            }
            walk(host, 0); return found
        }
        /// The rooms' own scrolling areas, left to right (not the strip they sit in).
        func columns() -> [CGRect] {
            func search(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(search) }
            let all = search(host).filter { $0.bounds.width > 350 && $0.bounds.height > 250 && !($0.documentView is NSTextView) }
            return all.filter { outer in !all.contains { $0 !== outer && $0.isDescendant(of: outer) } }.map { host.convert($0.bounds, from: $0) }.sorted { $0.minX < $1.minX }
        }
        func rows() -> [Row] {
            let all = nodes()
            return columns().map { column in
                let mine = all.filter { $0.label != "Resize chat column" && $0.frame.midX > column.minX && $0.frame.midX < column.maxX }
                return Row(column: column, pill: mine.first { $0.id == "room.column.replying" }, buttons: mine.filter { $0.id != "room.column.replying" }.sorted { $0.frame.minX < $1.frame.minX })
            }
        }

        // MARK: What each thing measures on its own
        var alone: [String: CGSize] = [:]
        func size(_ key: String, _ view: AnyView) -> CGSize { if let known = alone[key] { return known }; let s = NSHostingView(rootView: view).fittingSize; alone[key] = s; return s }
        func button(_ title: String) -> CGSize { size("b" + title, AnyView(Button(title) {}.buttonStyle(SoftAccentButtonStyle()).fixedSize())) }
        func plus(_ n: Int) -> CGFloat { size("+\(n)", AnyView(Text("+\(n)").font(.system(size: 11, weight: .semibold).monospacedDigit()).fixedSize())).width }
        /// Ari (31 alone, 26.5 beside avatars), then 20-point avatars 2.5 apart and 2.5 from the end, or "+n" in its own margins.
        func pillWidth(_ shown: Int, of n: Int) -> CGFloat { 26.5 + (shown == 0 ? 4.5 : CGFloat(shown) * 22.5 + (shown < n ? 12 + plus(n - shown) : 2.5)) }
        /// The pill is as tall as Last read and Latest, whatever they measure.
        let tall = button("Latest ↓").height
        check(tall == button("Last read ↑").height && tall == 25, "Last read and Latest are \(tall) points tall")
        func fitting(_ n: Int, in space: CGFloat) -> Int { (0...n).last { pillWidth($0, of: n) <= space + 0.01 } ?? 0 }
        func sentence(_ who: [String]) -> String { who.count == 1 ? who[0] + " is replying" : who.dropLast().joined(separator: ", ") + " and " + who[who.count - 1] + " are replying" }
        func title(_ node: Node) -> String {
            guard node.id == "room.questions" else { return node.label }
            return "Questions ↑ " + (node.label.split(separator: " ").first.map(String.init) ?? "")   // every arrow is the same width
        }

        // MARK: Driving a room
        var answering: [[UUID]] = Array(repeating: [], count: 4)
        /// Six replies at the end of the room; the first is really under way.
        func begin(_ n: Int) throws {
            let id = rooms[n].id
            try wait("room \(n + 1) is connected") { store.columnState(id).map { !$0.connecting && !$0.needsConnection } == true }
            if n == 0 { store.conversation.draft = "A question for everyone." } else { store.setDraft("A question for everyone.", for: id) }
            try wait("room \(n + 1) can send") { store.columnState(id)?.canSend == true }
            store.send(in: id)
            try wait("room \(n + 1) is replying") { store.columnState(id)?.busy == true && messages(n).last?.state == "streaming" }
            let mine = messages(n).last!.id
            store.updateConversation(id) { room in
                // In the chat they stand in the opposite order to the teammate row.
                for author in authors.dropFirst().reversed() { room.messages.append(Message(author: author, text: "", state: "streaming")) }
                for i in room.messages.indices.suffix(6) { room.messages[i].text = "Words from this teammate, already on the page." }
            }
            answering[n] = [mine] + messages(n).suffix(5).reversed().map(\.id)
        }
        func replying(_ n: Int, _ who: Set<Int>) {
            store.updateConversation(rooms[n].id) { room in
                for (k, id) in answering[n].enumerated() { if let i = room.messages.firstIndex(where: { $0.id == id }) { let state = who.contains(k) ? "streaming" : "completed"; if room.messages[i].state != state { room.messages[i].state = state } } }
            }
        }
        func questions(_ n: Int, _ count: Int) {
            store.updateConversation(rooms[n].id) { room in
                var left = count
                for i in room.messages.indices.reversed() where room.messages[i].ask != nil { room.messages[i].ask?.answer = left > 0 ? nil : "Yes"; left -= 1 }
            }
        }
        enum Ways: String, CaseIterable { case none = "no way back", latest = "Latest", recent = "Back to recent", readLatest = "Last read + Latest", readRecent = "Last read + Back to recent", read = "Last read" }
        func ways(_ n: Int, _ ways: Ways) {
            let room = ui(n)
            room.shownLimit = [.recent, .readRecent].contains(ways) ? RoomDisplayWindow.normal + 20 : RoomDisplayWindow.normal
            if [.none, .recent, .read].contains(ways) { room.resumeFollowing(.latest) } else { room.pauseFollowing(.reading) }
            // Last read points at a message that is drawn but out of sight, above.
            room.roundPrompt = [.read, .readLatest, .readRecent].contains(ways) ? messages(n).dropLast(40).last { $0.author == "Jason" }?.id : nil
        }
        func scrollUp(_ n: Int, _ points: CGFloat) {
            func search(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(search) }
            let all = search(host).filter { $0.bounds.width > 350 && $0.bounds.height > 250 && !($0.documentView is NSTextView) }
            let each = all.filter { outer in !all.contains { $0 !== outer && $0.isDescendant(of: outer) } }.sorted { host.convert($0.bounds, from: $0).minX < host.convert($1.bounds, from: $1).minX }
            guard each.indices.contains(n), let document = each[n].documentView else { return }
            let clip = each[n].contentView, end = document.frame.height - clip.bounds.height
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: clip.isFlipped ? max(0, end - points) : points)); each[n].reflectScrolledClipView(clip)
        }

        // MARK: The rule, for one row
        /// Problems with this row: buttons at their own full size, on one line, inside the row and apart; the
        /// pill at the left with exactly as many avatars as the space allows, named in full.
        func problems(_ row: Row, who active: [String]) -> [String] {
            let roster = store.recipientPills.compactMap { names[$0] }
            let who = roster.filter(active.contains) + active.filter { !roster.contains($0) }
            var bad: [String] = []
            let left = row.column.minX + 24, right = row.column.maxX - 24
            for b in row.buttons {
                let want = button(title(b))
                if abs(b.frame.width - want.width) > 0.6 || abs(b.frame.height - want.height) > 0.6 { bad.append(String(format: "“%@” is %.1f × %.1f, not %.1f × %.1f", title(b), b.frame.width, b.frame.height, want.width, want.height)) }
            }
            if let last = row.buttons.last, abs(last.frame.maxX - right) > 0.6 { bad.append(String(format: "the buttons end %.1f points from the row's end", right - last.frame.maxX)) }
            for (a, b) in zip(row.buttons, row.buttons.dropFirst()) where abs(b.frame.minX - a.frame.maxX - 8) > 0.6 { bad.append(String(format: "“%@” and “%@” are %.1f apart", title(a), title(b), b.frame.minX - a.frame.maxX)) }
            guard !who.isEmpty else { if row.pill != nil { bad.append("a pill while nobody is replying") }; return bad }
            guard let pill = row.pill else { return bad + ["no pill"] }
            if pill.label != sentence(who) { bad.append("VoiceOver says “\(pill.label)”") }
            if pill.help != sentence(who) { bad.append("hover says “\(pill.help)”") }
            if abs(pill.frame.minX - left) > 0.6 { bad.append(String(format: "the pill starts %.1f points in", pill.frame.minX - left)) }
            let space = (row.buttons.first.map { $0.frame.minX - 8 } ?? right) - left
            if pill.frame.width > space + 0.6 { bad.append(String(format: "the pill is %.1f wide in %.1f", pill.frame.width, space)) }
            let want = fitting(who.count, in: space)
            if abs(pill.frame.width - pillWidth(want, of: who.count)) > 0.6 || abs(pill.frame.height - tall) > 0.01 { bad.append(String(format: "the pill is %.1f × %.1f; %d of %d avatars in %.1f points is %.1f", pill.frame.width, pill.frame.height, want, who.count, space, pillWidth(want, of: who.count))) }
            if let b = row.buttons.first, abs(b.frame.minY - pill.frame.minY) > 0.01 || abs(b.frame.maxY - pill.frame.maxY) > 0.01 { bad.append("the pill and the buttons don't line up: \(pill.frame), \(b.frame)") }
            if want == 0 { bad.append(String(format: "no avatar beside Ari in %.1f points", space)) }   // never in a real room
            return bad
        }
        func shown(_ row: Row, of n: Int) -> String {
            guard let pill = row.pill, n > 0 else { return "-" }
            let k = (0...n).min { abs(pillWidth($0, of: n) - pill.frame.width) < abs(pillWidth($1, of: n) - pill.frame.width) }!
            return k == 0 ? "Ari" : "\(k)" + (k < n ? "+\(n - k)" : "")
        }
        func capture(_ rect: CGRect? = nil) -> NSBitmapImageRep? {
            let area = rect ?? host.bounds
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(area.width * 2), pixelsHigh: Int(area.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
            rep.size = area.size
            let inView = host.isFlipped ? area : CGRect(x: area.minX, y: host.bounds.height - area.maxY, width: area.width, height: area.height)
            host.cacheDisplay(in: inView, to: rep)
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            host.effectiveAppearance.performAsCurrentDrawingAppearance { SilkwireTheme.windowNSColor.setFill(); CGRect(origin: .zero, size: area.size).fill(using: .destinationOver) }
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }
        func save(_ name: String, _ rect: CGRect? = nil) {
            guard let shots, let png = capture(rect)?.representation(using: .png, properties: [:]) else { return }
            try? png.write(to: shots.appendingPathComponent(name + ".png")); print("SHOT " + name)
        }
        func strip(_ row: Row) -> CGRect { CGRect(x: row.column.minX, y: row.column.maxY - 60, width: row.column.width, height: 60).integral }

        // MARK: 1. Every mix of buttons, one to four rooms side by side, at the narrowest width
        try mount(4, width: 520)
        store.connect()
        for n in 0..<4 { try begin(n) }
        pump(0.5)
        check((0..<4).allSatisfy { store.columnState(rooms[$0].id)?.busy == true }, "four rooms side by side are replying")
        func settleRow(_ count: Int, _ way: Ways, up: CGFloat = 260) {
            // Last read stands on its own when "Auto-scroll replies by default" is off in Settings.
            store.setAutoScroll(way != .read)
            for n in 0..<count { ways(n, way) }
            pump(0.15)
            for n in 0..<count { scrollUp(n, way == .none || way == .recent ? 0 : way == .latest ? 60 : up) }
            pump(0.25)
            for n in 0..<count { ways(n, way) }   // a scroll measured at the end may have turned following back on
            pump(0.15)
            // The row reads positions measured since it was last drawn: draw it once more.
            for n in 0..<count { let now = Set(answering[n].indices.filter { k in messages(n).first { $0.id == answering[n][k] }?.state == "streaming" }); replying(n, now.symmetricDifference([0])); pump(0.1); replying(n, now) }
            pump(0.2)
        }
        /// The first room's row, once it is on screen.
        func firstRow() throws -> Row { try wait("a row with its column") { !columns().isEmpty }; return rows()[0] }
        if wanted("mixes") || wanted("read") {
            for count in 1...4 {
                try mount(count, width: 520)
                check(columns().count == count && columns().allSatisfy { abs($0.width - 520) < 3 }, "\(count) room\(count == 1 ? "" : "s") on screen, 520 points each (\(columns().map { Int($0.width) }))")
                for q in [0, 3, 12] {
                    for way in Ways.allCases where only?.contains("read") != true || way == .read {
                        for n in 0..<count { questions(n, q); replying(n, []) }
                        settleRow(count, way)
                        // Wait until every room shows the buttons asked for; the mix itself is checked below.
                        func ready() -> Bool {
                            rows().allSatisfy { r in let t = r.buttons.map(title).joined(separator: "|"); return t.contains("Last read") == [.read, .readLatest, .readRecent].contains(way) && t.contains("Latest") == [.latest, .readLatest].contains(way) && t.contains("Back to recent") == [.recent, .readRecent].contains(way) }
                        }
                        for _ in 0..<4 where !ready() { print("    settling again: \(count), \(q), \(way.rawValue)"); settleRow(count, way) }
                        var bad: [String] = [], table: [String] = [], still: [[CGRect]] = []
                        // Nobody, then one to six, then finishing one by one from the first.
                        let steps: [[Int]] = [[], [0], [0, 1], [0, 1, 2], [0, 1, 2, 3], [0, 1, 2, 3, 4], [0, 1, 2, 3, 4, 5], [1, 2, 3, 4, 5], [2, 3, 4, 5], [3, 4, 5], [4, 5], [5], [],
                                              // Arriving in reverse, then finishing one by one from the last.
                                              [5], [4, 5], [3, 4, 5], [2, 3, 4, 5], [1, 2, 3, 4, 5], [0, 1, 2, 3, 4, 5], [0, 1, 2, 3, 4], [0, 1, 2, 3], [0, 1, 2], [0, 1], [0], []]
                        var titles = Set<String>()
                        for who in steps {
                            for n in 0..<count { replying(n, Set(who)) }
                            pump(0.05)
                            let now = rows()
                            if now.count != count { bad.append("\(now.count) rooms measured") }
                            for (n, row) in now.enumerated() {
                                titles.insert(row.buttons.map(title).joined(separator: " | "))
                                bad += problems(row, who: who.map { authors[$0] }).map { "room \(n + 1), \(who.count) replying: \($0)" }
                                if still.indices.contains(n) { if still[n] != row.buttons.map(\.frame) { bad.append("room \(n + 1), \(who.count) replying: a button moved") } } else { still.append(row.buttons.map(\.frame)) }
                            }
                            if let first = now.first { table.append(shown(first, of: who.count)) }
                        }
                        check(bad.isEmpty, "\(count) room\(count == 1 ? "" : "s"), \(q) questions, \(way.rawValue) [\(titles.sorted().joined(separator: "; "))]: \(table.joined(separator: " "))" + (bad.isEmpty ? "" : " — \(bad.count) problems, first: " + bad.prefix(3).joined(separator: "; ")))
                        check(titles.count == 1 && titles.first!.contains("Questions") == (q > 0) && titles.first!.contains("Last read") == [.read, .readLatest, .readRecent].contains(way) && titles.first!.contains("Latest") == [.latest, .readLatest].contains(way) && titles.first!.contains("Back to recent") == [.recent, .readRecent].contains(way), "    that mix, and no other, was on screen in every room throughout")
                    }
                }
            }
        }

        // MARK: 2. Dragging the room's edge back and forth without letting go
        if wanted("drag") {
            try mount(1, width: 520); host.frame.size.width = 1500; window.setContentSize(NSSize(width: 1500, height: 1000)); pump(0.5)
            for q in [0, 12] {
                questions(0, q); replying(0, [0, 1, 2, 3, 4, 5]); settleRow(1, .readRecent)
                func post(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) {
                    window.pointer = NSPoint(x: x, y: y)
                    if let e = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) { NSApp.postEvent(e, atStart: false) }
                    pump(0.03)
                }
                let column = columns()[0], x = nodes().first { $0.label == "Resize chat column" }?.frame.midX ?? column.maxX, y = host.bounds.height - column.midY
                var bad: [String] = [], widths = Set<Int>(), seen = Set<String>(), steps = 0
                post(.mouseMoved, x, y); post(.leftMouseDown, x, y)
                for _ in 0..<3 {
                    for offset in Array(stride(from: 0, through: 340, by: 11)) + Array(stride(from: 340, through: 0, by: -13)) {
                        post(.leftMouseDragged, x + CGFloat(offset), y); steps += 1
                        let row = rows()[0]; widths.insert(Int(row.column.width)); seen.insert(shown(row, of: 6))
                        bad += problems(row, who: authors).map { "at \(Int(row.column.width)): \($0)" }
                    }
                }
                post(.leftMouseUp, x, y)
                check(widths.min()! <= 522 && widths.max()! >= 840, "the drag really moved the room's edge: \(widths.count) widths, \(widths.min()!) to \(widths.max()!)")
                check(bad.isEmpty, "\(q) questions: \(steps) steps of one drag, narrower and wider three times; pills seen: \(seen.sorted().joined(separator: ", "))" + (bad.isEmpty ? "" : " — \(bad.count) problems, first: " + bad.prefix(3).joined(separator: "; ")))
                defaults.set(520.0, forKey: widthKey); pump(0.3)
            }
        }

        // MARK: 2b. The exact width where an avatar turns into "+N", half a point at a time
        if wanted("edge") {
            try mount(1, width: 520); host.frame.size.width = 1500; window.setContentSize(NSSize(width: 1500, height: 1000)); pump(0.5)
            for n in [2, 4, 6] {
                defaults.set(520.0, forKey: widthKey); pump(0.3)
                questions(0, 12); replying(0, Set(0..<n)); settleRow(1, .readRecent)
                let who = Array(authors.prefix(n)), start = try firstRow()
                var bad: [String] = [], last = shown(start, of: n), turns: [(CGFloat, String, String)] = [], measured = 0, resettled = 0
                func at(_ width: Double) -> Row? {
                    defaults.set(width, forKey: widthKey)
                    for _ in 0..<40 { pump(0.01); if let c = columns().first, abs(c.width - start.column.width - CGFloat(width - 520)) < 0.01 { pump(0.02); return rows().first } }
                    return nil
                }
                // Places are taken from the room's right and bottom edges: the typing box below re-wraps its own
                // teammate chips at some widths, which moves the end of the whole conversation.
                func look(_ width: Double) -> String {
                    guard var row = at(width) else { bad.append("\(width): the room did not take that width"); return "" }
                    // Re-wrapping the chat can bring the round's start into view, and Last read goes away by itself.
                    // Scroll back up, so this stays about the width with all three buttons there.
                    if row.buttons.count != 3 { resettled += 1; settleRow(1, .readRecent); row = rows()[0] }
                    measured += 1
                    bad += problems(row, who: who).map { "at \(width): \($0)" }
                    if row.buttons.count != 3 || zip(row.buttons, start.buttons).contains(where: { abs(($0.frame.minX - row.column.maxX) - ($1.frame.minX - start.column.maxX)) > 0.01 || $0.frame.size != $1.frame.size || abs(($0.frame.minY - row.column.maxY) - ($1.frame.minY - start.column.maxY)) > 0.01 }) { bad.append("at \(width): a button moved or changed: \(row.buttons.map { "\(title($0)) \($0.frame)" }) in \(row.column), first \(start.buttons.map(\.frame)) in \(start.column)") }
                    return shown(row, of: n)
                }
                for step in 0...200 {
                    let width = 520 + Double(step) / 2, now = look(width)
                    if now != last { turns.append((CGFloat(width), last, now)); last = now }
                }
                // Back and forth across each turn.
                for turn in turns { for _ in 0..<5 { if look(Double(turn.0) - 0.5) != turn.1 || look(Double(turn.0)) != turn.2 { bad.append("at \(turn.0): not the same going back") } } }
                check(bad.isEmpty && last == "\(n)" && measured > 200, "\(n) replying, room 520 to 620 points by halves: \(shown(start, of: n)) at 520" + turns.map { ", \($0.2) from \($0.0)" }.joined() + "; no button moved or wrapped (\(measured) looks, scrolled back up \(resettled) times)" + (bad.isEmpty ? "" : " — \(bad.count) problems, first: " + bad.prefix(3).joined(separator: "; ")))
            }
            // A room can't hold 999 open questions here, so this one is worked out from measured sizes.
            let space = 520 - 48 - 24 - button("Questions ↑ 999").width - button("Last read ↑").width - button("Back to recent ↓").width
            check(fitting(6, in: space) >= 1, String(format: "even “Questions ↑ 999” beside Last read and Back to recent leaves %.1f points at the narrowest width: Ari and %d avatar(s), +%d", space, fitting(6, in: space), 6 - fitting(6, in: space)))
            defaults.set(520.0, forKey: widthKey); pump(0.3)
        }

        // MARK: 3. Drawn frames while teammates start and finish: each is one of the settled pictures
        func bytes(_ rep: NSBitmapImageRep?) -> Data { rep.flatMap { r in r.bitmapData.map { Data(bytes: $0, count: r.bytesPerRow * r.pixelsHigh) } } ?? Data() }
        if wanted("frames") {
            for (choice, still) in [(ThemeChoice.midnight, true), (.parchment, true), (.phosphor, true), (.midnight, false)] {
                store.setReduceMotion(still)
                replying(0, []); try mount(1, width: 520, theme: choice)
                // As in the app, the reply starts in a window that is already open. (Opening a window on a room
                // that is already replying is a different matter: see the receipt.)
                questions(0, 12); settleRow(1, .readRecent, up: 1400)
                let quiet = try firstRow(); replying(0, [0, 1, 2, 3, 4, 5]); pump(0.6)
                check(try firstRow().buttons.map(\.frame) == quiet.buttons.map(\.frame), "\(choice.rawValue), Reduce Motion \(still ? "on" : "off"): the buttons stay put when the first reply starts")
                // Scrolled back to finished replies, so what is behind the row stays the same.
                let row = try firstRow(), first = row.buttons[0].frame, pillArea = CGRect(x: row.column.minX + 24 + 30, y: first.minY - 1, width: first.minX - 4 - row.column.minX - 54, height: 28).integral
                let buttonArea = CGRect(x: first.minX, y: first.minY, width: row.buttons.last!.frame.maxX - first.minX, height: first.height).integral
                let words = ui(0).rowFrames.frames.filter { $0.value.maxY > 0 && $0.value.minY < row.column.height - 70 }
                var extra = 0, frames = 0, moved = 0, worst: CGFloat = 0
                for who: Set<Int> in [[1, 2, 3, 4, 5], [2, 3, 4, 5], [4, 5], [5], [0, 5], [0, 1, 2, 5], [0, 1, 2, 3, 4, 5]] {
                    var pills: [Data] = [bytes(capture(pillArea))]; let buttons = bytes(capture(buttonArea))
                    onTick = {
                        frames += 1
                        let now = bytes(capture(pillArea)); if pills.last != now { pills.append(now) }
                        if bytes(capture(buttonArea)) != buttons { moved += 1 }
                        for (id, frame) in words { if let y = ui(0).rowFrames.frames[id]?.minY { worst = max(worst, abs(y - frame.minY)) } }
                    }
                    replying(0, who); pump(0.5); onTick = nil
                    if pills.count != 2 { extra += 1; print("    \(pills.count) different pills drawn going to \(who.sorted())") }
                }
                let name = "\(choice.rawValue), Reduce Motion \(still ? "on" : "off")"
                check(frames > 20 && extra == 0, "\(name): each change goes straight from one avatar set to the next, with no in-between frame (\(frames) frames)")
                check(moved == 0, "\(name): the buttons' pixels never change while teammates start and finish (\(moved) frames differ)")
                check(!words.isEmpty && worst < 0.5, String(format: "%@: the words above don't move (%d rows, most %.1f points)", name, words.count, worst))
            }
            store.setReduceMotion(true)
        }

        // MARK: 4. The last question is answered: the button fades out, then the pill grows
        if wanted("fade") {
            store.setReduceMotion(false)
            replying(0, []); try mount(1, width: 520)
            questions(0, 1); settleRow(1, .readRecent); replying(0, [0, 1, 2, 3, 4, 5]); pump(0.6)
            let before = try firstRow(), start = Date(); var log: [(Double, CGFloat, Bool)] = []
            guard let button = before.buttons.first?.frame else { throw nativeFailure("no Questions button: \(before)") }
            let quiet = CGRect(x: button.minX, y: button.minY, width: button.width, height: button.height).integral
            let full = bytes(capture(quiet)); var faded: [(Double, Data)] = []
            onTick = { let t = Date().timeIntervalSince(start); guard let r = rows().first else { return }; log.append((t, r.pill?.frame.maxX ?? 0, r.buttons.contains { $0.id == "room.questions" })); faded.append((t, bytes(capture(quiet)))) }
            questions(0, 0); pump(1.2); onTick = nil
            let grew = log.first { $0.1 > before.pill!.frame.maxX + 1 }?.0 ?? -1, after = rows()[0]
            let changing = zip(faded, faded.dropFirst()).filter { $0.1 != $1.1 }.map { $1.0 }
            print(String(format: "    pill %.1f → %.1f wide; grew at %.2f s; the button's place last changed at %.2f s, %d times; first frame %@", before.pill!.frame.width, after.pill!.frame.width, grew, changing.last ?? -1, changing.count, faded.first?.1 == full ? "unchanged" : "changed"))
            check(grew > 0.3, String(format: "the pill keeps clear of the Questions button until it has faded (grew after %.2f s)", grew))
            check(problems(after, who: authors).isEmpty, "then it takes the space: \(shown(after, of: 6)) " + problems(after, who: authors).joined(separator: "; "))
            // And back: the button returns and the pill makes room at once.
            var overlaps = 0
            onTick = { guard let r = rows().first else { return }; if let q = r.buttons.first(where: { $0.id == "room.questions" }), let p = r.pill, p.frame.maxX > q.frame.minX - 7.4 { overlaps += 1 } }
            questions(0, 1); pump(0.8); onTick = nil
            check(overlaps == 0 && problems(rows()[0], who: authors).isEmpty, "a new question: the pill makes room at once (\(overlaps) overlapping frames)")
            store.setReduceMotion(true)
        }

        // MARK: 5. The pill on its own, at every width down to Ari alone (tighter than a real room gets)
        if wanted("alone") {
            var bad: [String] = [], seen = Set<String>(), tried = 0
            for n in 1...6 {
                let who = Array(authors.prefix(n))
                // Every 3 points, and each avatar's exact width with half a point less.
                for width in (Array(stride(from: CGFloat(31), through: 182, by: 3)) + (1...n).flatMap { [pillWidth($0, of: n), pillWidth($0, of: n) - 0.5] }).sorted() {
                    if window != nil { window.orderOut(nil); window.contentView = nil; window.close() }
                    host = PillHost(rootView: AnyView(Color.clear.frame(width: width, height: 28).overlay(alignment: .leading) { RoomReplyingLine(busy: true, replying: who, stopping: false, reduceMotion: true) }.frame(width: 300, height: 60, alignment: .leading)))
                    host.frame = NSRect(x: 0, y: 0, width: 300, height: 60)
                    window = PillWindow(contentRect: host.bounds, styleMask: [.titled], backing: .buffered, defer: false); window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil); pump(0.02)
                    tried += 1
                    guard let pill = nodes().first(where: { $0.id == "room.column.replying" }) else { bad.append("\(n) in \(width): no pill"); continue }
                    let want = fitting(n, in: width); seen.insert(want == 0 ? "Ari" : "\(want)" + (want < n ? "+\(n - want)" : ""))
                    if abs(pill.frame.width - pillWidth(want, of: n)) > 0.6 || pill.frame.minX > 0.6 || pill.label != sentence(who) || pill.help != sentence(who) { bad.append("\(n) in \(width): \(pill), wanted \(want) avatars") }
                }
            }
            check(bad.isEmpty && seen.contains("Ari"), "one to six teammates at \(tried) widths from 31 to 182 points: as many avatars as fit, then Ari alone; seen \(seen.sorted().joined(separator: ", "))" + (bad.isEmpty ? "" : " — \(bad.count) problems, first: " + bad.prefix(2).joined(separator: "; ")))
        }

        // MARK: 5b. What is drawn: the order, and Ari inside the pill all the way round
        func lone(_ view: some View, look choice: ThemeChoice = .midnight) {
            if window != nil { window.orderOut(nil); window.contentView = nil; window.close() }
            host = PillHost(rootView: AnyView(Color.clear)); host.frame = NSRect(x: 0, y: 0, width: 300, height: 60)
            window = PillWindow(contentRect: host.bounds, styleMask: [.titled], backing: .buffered, defer: false); window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
            theme(choice); pump(0.05)
            // Shown in a window that is already open, as a reply starting is.
            host.rootView = AnyView(view.frame(width: 300, height: 60, alignment: .leading).environment(\.colorScheme, choice == .parchment ? .light : .dark)); pump(0.1)
        }
        func line(_ who: [String], still: Bool = true) -> RoomReplyingLine { RoomReplyingLine(busy: true, replying: who, stopping: false, reduceMotion: still) }
        if wanted("drawn") {
            func avatar(_ k: Int) -> Data { bytes(capture(CGRect(x: 29 + CGFloat(k) * 22.5 + 3, y: 23, width: 14, height: 14))) }
            var single: [String: Data] = [:]
            for who in ordered { lone(line([who])); single[who] = avatar(0) }
            check(Set(single.values).count == 6, "six teammates, six different avatars drawn")
            for n in 1...6 {
                let late = ordered.suffix(n).reversed().map { Message(author: $0, text: "Reply", state: "streaming") }
                lone(line(RoomReplyingLine.replying(in: late, row: row)))
                let wrong = ordered.suffix(n).enumerated().filter { avatar($0.offset) != single[$0.element] }.map(\.element)
                check(wrong.isEmpty, "\(n) arriving in reverse: the avatars drawn are in the teammate row's order" + (wrong.isEmpty ? "" : ", but not " + wrong.joined(separator: ", ")))
            }
            /// Rows (or columns) of the window with anything drawn in them, in points, at 2x.
            func ink(_ rect: CGRect, than blank: NSBitmapImageRep) -> CGRect? {
                guard let now = capture(rect), let a = now.bitmapData, let b = blank.bitmapData else { return nil }
                var box = CGRect.null
                for y in 0..<now.pixelsHigh { for x in 0..<now.pixelsWide { let i = y * now.bytesPerRow + x * 4; if (0..<3).contains(where: { abs(Int(a[i + $0]) - Int(b[i + $0])) > 10 }) { box = box.union(CGRect(x: CGFloat(x) / 2, y: CGFloat(y) / 2, width: 0.5, height: 0.5)) } } }
                return box.isNull ? nil : box
            }
            let area = CGRect(x: 0, y: 0, width: 29, height: 60)   // up to the first avatar
            for choice in [ThemeChoice.midnight, .parchment, .phosphor] {
                theme(choice)
                // The same pill with nobody drawn in it is the blank to compare with.
                lone(Color.clear.frame(width: 100, height: 25).background(SilkwireTheme.canvas.opacity(0.92), in: Capsule()), look: choice); let blank = capture(area)!
                lone(line(["Claude"]), look: choice); let upright = ink(area, than: blank) ?? .zero
                check(upright.height > 20 && upright.width > 20 && upright.height <= 25 && upright.minY >= 17.5 && upright.maxY <= 42.5, "\(choice.rawValue), still: Ari is \(upright.width) × \(upright.height) points, bigger than the 20-point avatars and inside the pill")
                lone(line(["Claude"], still: false), look: choice)
                var turned = Set<Data>(), reach = CGRect.null
                let end = Date().addingTimeInterval(2.2)
                while Date() < end { pump(0.02); turned.insert(bytes(capture(area))); if let box = ink(area, than: blank) { reach = reach.union(box) } }
                check(turned.count > 20 && reach.minY >= 17.5 && reach.maxY <= 42.5, "\(choice.rawValue), turning: in \(turned.count) different frames she stays inside the pill (\(reach.minY - 17.5) to \(reach.maxY - 17.5) of 25)")
            }
        }

        // MARK: 5c. Close-ups of the pill beside Last read, six times the size
        if wanted("closeup") {
            for own in [true, false] {
                if !own { try TeammateAvatarPictures.shared.reset("codex") }
                for choice in [ThemeChoice.midnight, .parchment, .phosphor] {
                    theme(choice)
                    for (name, who) in [("six", ordered), ("grok", ["Grok"])] {
                        let picture = ImageRenderer(content: HStack(spacing: 8) { line(who); Button("Last read ↑") {}.buttonStyle(SoftAccentButtonStyle()) }.tint(SilkwireTheme.accent).frame(width: name == "grok" ? 190 : 300, alignment: .leading).padding(8).background(Color(nsColor: SilkwireTheme.windowNSColor)).environment(\.colorScheme, choice == .parchment ? .light : .dark))
                        picture.scale = name == "grok" ? 16 : 6
                        var image: CGImage?; host.effectiveAppearance.performAsCurrentDrawingAppearance { image = picture.cgImage }
                        if let shots, let image { try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: shots.appendingPathComponent("closeup-\(choice.rawValue)-\(name)\(own ? "-own-picture" : "").png")); print("SHOT closeup \(choice.rawValue) \(name)") }
                    }
                }
            }
            try TeammateAvatarPictures.shared.change("codex", from: faceFile)
        }

        // MARK: 6. Pictures
        if wanted("pictures") {
            for choice in [ThemeChoice.midnight, .parchment, .phosphor] {
                try mount(1, width: 520, theme: choice)
                for (name, q, way, who) in [("two-replying-all-buttons", 12, Ways.readRecent, [1, 3]), ("six-replying-all-buttons", 12, .readRecent, [0, 1, 2, 3, 4, 5]), ("six-replying-latest", 3, .readLatest, [0, 1, 2, 3, 4, 5]), ("six-replying-no-buttons", 0, .none, [0, 1, 2, 3, 4, 5]), ("nobody-all-buttons", 12, .readRecent, [])] {
                    questions(0, q); replying(0, Set(who)); settleRow(1, way); pump(0.5)
                    let row = try firstRow()
                    check(problems(row, who: who.map { authors[$0] }).isEmpty, "\(choice.rawValue) \(name): \(shown(row, of: who.count)) " + problems(row, who: who.map { authors[$0] }).joined(separator: "; "))
                    save("\(choice.rawValue)-\(name)", strip(row))
                    if name.hasPrefix("two") { save("\(choice.rawValue)-room") }
                }
                try mount(4, width: 520, theme: choice)
                for n in 0..<4 { questions(n, [12, 3, 0, 12][n]); replying(n, Set(0..<[2, 6, 4, 1][n])) }
                settleRow(4, .readRecent); pump(0.5)
                let all = rows()
                for (n, row) in all.enumerated() { let who = Array(authors.prefix([2, 6, 4, 1][n])); check(problems(row, who: who).isEmpty, "\(choice.rawValue), four rooms, room \(n + 1): \(shown(row, of: who.count)) " + problems(row, who: who).joined(separator: "; ")) }
                save("\(choice.rawValue)-four-rooms")
            }
        }
        // MARK: 7. Stop: the pill keeps its avatars, and hover and VoiceOver say it is stopping
        if wanted("stop") {
            try mount(1, width: 520); questions(0, 12); replying(0, [0, 1]); settleRow(1, .readRecent)
            let before = try firstRow()
            store.stop(in: rooms[0].id); pump(0.4)
            let after = rows()[0], state = store.columnState(rooms[0].id)
            print("    pstop busy \(state?.busy ?? false) stopping \(state?.stopping ?? false): \(after.pill.map { "\($0.label) / \($0.help) / \($0.frame.width)" } ?? "no pill"), was \(before.pill!.frame.width)")
            if state?.stopping == true { check(after.pill?.label.hasPrefix("Stopping ") == true && after.pill?.help == after.pill?.label && after.buttons.map(\.frame) == before.buttons.map(\.frame), "after Stop: “\(after.pill?.label ?? "")”, and the buttons stay put") }
            else { check(false, "Stop is still being wound down") }
        }
        onTick = nil
        if window != nil { window.orderOut(nil); window.contentView = nil; window.close() }
        window = nil; host = nil
        print("\(checks - failures) of \(checks) checks passed")
        if failures > 0 { exit(1) }
    }

    /// What hovering this point says: the question AppKit asks SwiftUI's own tooltip owner there.
    @MainActor static func tooltip(in host: NSView, at point: CGPoint) -> String? {
        let ask = NSSelectorFromString("dynamicToolTipStringAtPoint:trackingRect:")
        typealias Ask = @convention(c) (NSObject, Selector, NSPoint, UnsafeMutablePointer<NSRect>?) -> Unmanaged<NSString>?
        // Rooms are drawn in a scroll view's own hosted view, which answers for them.
        func search(_ view: NSView) -> String? {
            for child in view.subviews.reversed() { if let found = search(child) { return found } }
            let local = view.convert(NSPoint(x: point.x, y: host.isFlipped ? point.y : host.bounds.height - point.y), from: host)
            guard view.bounds.contains(local) else { return nil }
            for owner in view.trackingAreas.compactMap({ $0.owner as? NSObject }) where owner.responds(to: ask) {
                var rect = NSRect.zero
                if let tip = unsafeBitCast(owner.method(for: ask), to: Ask.self)(owner, ask, local, &rect)?.takeUnretainedValue() as String?, !tip.isEmpty { return tip }
            }
            return nil
        }
        return search(host)
    }
}
