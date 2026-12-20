import AppKit
import Foundation
import SwiftUI
import Vision

// Beta 14 sidebar (Eve's saved a26c88a, Jason's Dec 7 mockup): one layout before and after a Project
// exists. Pictures from the app's own room view with made-up libraries, parked off screen. No
// provider is contacted and nothing is signed in: every teammate is a local fixture transport.
//
// Scenes:
//   jason    one agent (ChatGPT), no Project, no collaboration rooms: Jason's own path
//   full     six agents and eight collaboration rooms in one Project (the mockup's shape)
//   details  two chats with one teammate, Silkwire's titles vs the person's, unread counts, a
//            teammate disconnected in the open chat, shared rooms that must stay listed
//   both     the folder-free chats plus a Project, built as a fixture (layout only: it does not
//            prove the Create Project transition, which needs the real form)

@MainActor private final class Beta14SidebarTransport: NativeAgentTransport {
    let refuse: Bool
    init(refuse: Bool) { self.refuse = refuse }
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        if refuse { throw nativeFailure("Fixture teammate is offline") }
        let value = saved ?? ProviderIdentity(id: "synthetic-sidebar-beta14-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class Beta14ShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct SidebarBeta14ShotsTests {
    struct Pixels {
        let image: CGImage, bytes: [UInt8], scale: CGFloat
        init?(_ image: CGImage, scale: CGFloat) {
            guard let data = image.dataProvider?.data as Data? else { return nil }
            self.image = image; self.bytes = [UInt8](data); self.scale = scale
        }
        var height: Int { image.height }
        func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let p = y * image.bytesPerRow + x * (image.bitsPerPixel / 8)
            return (Int(bytes[p]), Int(bytes[p + 1]), Int(bytes[p + 2]))
        }
        func luma(_ x: Int, _ y: Int) -> Double { let c = rgb(x, y); return 0.2126 * Double(c.0) + 0.7152 * Double(c.1) + 0.0722 * Double(c.2) }
        /// Rows (points) between `from` and `to` where a 1 pt horizontal line crosses column `x`: the
        /// first pixel row of each sharp change in brightness down the column, changes closer than 2 pt merged.
        func lines(x: CGFloat, from: CGFloat, to: CGFloat, contrast: Double = 6) -> [CGFloat] {
            let px = Int(x * scale)
            var found: [CGFloat] = []
            var y = max(1, Int(from * scale))
            while y < min(height - 1, Int(to * scale)) {
                if abs(luma(px, y) - luma(px, y - 1)) > contrast {
                    let at = CGFloat(y) / scale
                    if found.last.map({ at - $0 > 2 }) ?? true { found.append(at) }
                }
                y += 1
            }
            return found
        }
        /// Strongly red pixels inside a rectangle (points): the disconnected "!".
        func redCount(_ rect: CGRect) -> Int {
            var n = 0
            for y in stride(from: Int(rect.minY * scale), to: Int(rect.maxY * scale), by: 1) {
                for x in stride(from: Int(rect.minX * scale), to: Int(rect.maxX * scale), by: 1) {
                    let c = rgb(x, y); if c.0 > 180 && c.1 < 90 && c.2 < 90 { n += 1 }
                }
            }
            return n
        }
    }
    struct Word { let text: String; let frame: CGRect }

    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let environment = ProcessInfo.processInfo.environment
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["NSTextInsertionPointBlinkPeriodOn"] = 1_000_000; arguments["NSTextInsertionPointBlinkPeriodOff"] = 0
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)

        let files = FileManager.default
        let keep: String? = environment["SILKWIRE_SIDEBAR_BETA14_SHOTS"] ?? environment["SILKWIRE_SOURCE_CHECKOUT"].map { $0 + "/output/sidebar-beta14-shots" }
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("sidebar-beta14-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? files.removeItem(at: shots) } }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("SidebarBeta14Shots-" + UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }

        var calendar = Calendar.current; calendar.timeZone = .current
        let fixed = calendar.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 14, minute: 50))!
        func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date { calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))! }
        let defaults = SilkwireDefaults.store
        let savedTheme = defaults.object(forKey: ThemeChoice.storageKey)
        defer { defaults.set(savedTheme, forKey: ThemeChoice.storageKey); ConversationView.sidebarWidthForScreenshots = nil; NSApplication.shared.appearance = nil }

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is Beta14ShotWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func wait(_ seconds: Double = 5, _ condition: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { if condition() { return true }; pump(0.05) }
            return condition()
        }
        func flatten(_ view: NSView) -> (CGImage, CGFloat)? {
            view.layoutSubtreeIfNeeded(); view.display()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let image = bitmap.cgImage else { return nil }
            let width = image.width, height = image.height
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
            var background = SilkwireTheme.windowNSColor.cgColor
            (view.window?.effectiveAppearance ?? view.effectiveAppearance).performAsCurrentDrawingAppearance {
                background = (view.window?.backgroundColor ?? SilkwireTheme.windowNSColor).usingColorSpace(.sRGB)?.cgColor ?? background
            }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let flat = context.makeImage() else { return nil }
            return (flat, CGFloat(width) / view.bounds.width)
        }
        func save(_ image: CGImage, _ name: String) {
            if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? png.write(to: shots.appendingPathComponent(name + ".png")) }
        }
        /// Words with their frames in points (top-left origin).
        func read(_ image: CGImage, scale: CGFloat) -> [Word] {
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            let w = CGFloat(image.width), h = CGFloat(image.height)
            return (request.results ?? []).compactMap { o in
                o.topCandidates(1).first.map { Word(text: $0.string, frame: CGRect(x: o.boundingBox.minX * w / scale, y: (1 - o.boundingBox.maxY) * h / scale, width: o.boundingBox.width * w / scale, height: o.boundingBox.height * h / scale)) }
            }
        }

        /// One fixture library, opened by the real store.
        func open(_ name: String, workspace: ConversationWorkspace, offline: Set<String> = []) throws -> ConversationStore {
            let root = base.appendingPathComponent(name).appendingPathComponent("Library")
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
            SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
            SetupModel.shared.reload()
            var profile = UserProfile(); profile.preferredName = "Robin"; profile.about = "I fix bikes."; profile.shareIntroduction = true
            try AgentBriefing.save(profile)
            TeammateAvatarPictures.folderOverride = root.appendingPathComponent("Teammate Avatars", isDirectory: true)
            TeammateAvatarPictures.shared.forgetCache()
            var workspace = workspace; workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
            let env = WorkspaceEnvironment(staging: true, library: root)
            let store = ConversationStore(directory: root, transportFactory: { agent, _ in Beta14SidebarTransport(refuse: offline.contains(agent)) }, environment: env, workspaceSandbox: env, sqlite: false)
            guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
            store.usageAttemptedForTesting(at: Date())
            return store
        }

        struct Shot { let words: [Word]; let pixels: Pixels; let sidebarWidth: CGFloat; let height: CGFloat
            func all(_ s: String) -> [Word] { words.filter { $0.text.localizedCaseInsensitiveContains(s) } }
            func first(_ s: String) -> Word? { all(s).first }
            var lines: [String] { words.map(\.text) }
        }
        var taken: [String] = []
        /// Draws the whole room window and keeps the sidebar part.
        func shoot(_ store: ConversationStore, _ name: String, width: CGFloat, height: CGFloat, theme: (choice: ThemeChoice, appearance: NSAppearance.Name)) -> Shot? {
            let (window, host) = present(store, width: width, height: height, theme: theme)
            defer { window.orderOut(nil); window.contentView = nil; window.close(); pump(0.2) }
            return capture(host, name, height: height)
        }
        func present(_ store: ConversationStore, width: CGFloat, height: CGFloat, theme: (choice: ThemeChoice, appearance: NSAppearance.Name)) -> (Beta14ShotWindow, NSView) {
            let appearance = NSAppearance(named: theme.appearance)
            defaults.set(theme.choice.rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = appearance
            ConversationView.sidebarWidthForScreenshots = width
            pump(0.4)
            let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.silkwireFixedNow, fixed)))
            host.appearance = appearance
            host.frame = NSRect(origin: .zero, size: NSSize(width: 1300, height: height))
            let window = Beta14ShotWindow(contentRect: host.bounds, styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.appearance = appearance; window.titlebarAppearsTransparent = true
            window.backgroundColor = SilkwireTheme.windowNSColor
            window.contentView = host
            window.orderFront(nil)
            for _ in 0..<8 { host.layoutSubtreeIfNeeded(); pump(0.25) }
            return (window, host)
        }
        func capture(_ host: NSView, _ name: String, height: CGFloat) -> Shot? {
            guard let (flat, scale) = flatten(host), let pixels = Pixels(flat, scale: scale) else { check(false, "\(name): picture drawn"); return nil }
            save(flat, name + "-window"); taken.append(name + "-window")
            // The split's edge: a column whose pixels change sharply all the way down.
            var edge: CGFloat = 0
            let mid = Int(height / 2 * scale)
            for x in Int(200 * scale)..<Int(420 * scale) where edge == 0 && abs(pixels.luma(x, mid) - pixels.luma(x - 2, mid)) > 6 {
                let rows = stride(from: Int(120 * scale), to: Int((height - 60) * scale), by: Int(40 * scale))
                if rows.filter({ abs(pixels.luma(x, $0) - pixels.luma(x - 2, $0)) > 3 }).count >= rows.underestimatedCount * 2 / 3 { edge = CGFloat(x) / scale }
            }
            let sidebarWidth = edge > 0 ? edge : (ConversationView.sidebarWidthForScreenshots ?? 300) + 20
            guard let crop = flat.cropping(to: CGRect(x: 0, y: 0, width: sidebarWidth * scale, height: CGFloat(flat.height))), let cropped = Pixels(crop, scale: scale) else { return nil }
            save(crop, name + "-sidebar"); taken.append(name + "-sidebar")
            let words = read(crop, scale: scale)
            print("\(name) reads: " + words.map { $0.text }.joined(separator: " | "))
            return Shot(words: words, pixels: cropped, sidebarWidth: sidebarWidth, height: height)
        }
        let midnight = (choice: ThemeChoice.midnight, appearance: NSAppearance.Name.darkAqua)
        let parchment = (choice: ThemeChoice.parchment, appearance: NSAppearance.Name.aqua)

        /// The two sections' minimum heights and the border between them, read off the picture.
        func sections(_ shot: Shot, _ label: String, emptyRooms: Bool) {
            guard let agentsTitle = shot.first("Agents & Rooms"), let roomsTitle = shot.first("Collaboration") else {
                check(false, "\(label): both section titles are on screen"); return
            }
            check(true, "\(label): both section titles are on screen")
            let gap = roomsTitle.frame.minY - agentsTitle.frame.minY
            check(gap >= SidebarLayout.agentsMinHeight - 4, "\(label): Agents & Rooms keeps at least its minimum height (\(Int(gap)) pt from its title to the next, minimum \(Int(SidebarLayout.agentsMinHeight)))")
            // A real border runs across the section; Parchment's paper grain is specks. So a line
            // counts only where it is found in two columns 60 pt apart (sidebar build: the Project
            // row is always shown now, which moved two grain specks into the one column read here).
            let columnA = shot.pixels.lines(x: SidebarSectionTitle.inset + 30, from: agentsTitle.frame.maxY + 4, to: roomsTitle.frame.minY - 2, contrast: 4)
            let columnB = shot.pixels.lines(x: SidebarSectionTitle.inset + 90, from: agentsTitle.frame.maxY + 4, to: roomsTitle.frame.minY - 2, contrast: 4)
            let border = columnA.filter { a in columnB.contains { abs($0 - a) <= 1 } }
            check(!border.isEmpty, "\(label): a border separates the two sections (at \(border.map { Int($0) }))")
            if emptyRooms {
                // The card's bottom edge, below Collaboration Rooms.
                let below = shot.pixels.lines(x: shot.sidebarWidth / 2, from: roomsTitle.frame.maxY + 6, to: shot.height - 40, contrast: 4)
                if let bottom = below.first, let top = border.last {
                    // From the border to the card's edge: the section plus the card's 10 pt bottom padding.
                    let tall = bottom - top - 1 - 10 + 1   // + the card's own 1 pt stroke, drawn inside it
                    print("\(label): border lines \(border.map { Int($0) }), lines below Collaboration \(below.map { Int($0) }), title \(Int(roomsTitle.frame.minY))-\(Int(roomsTitle.frame.maxY))")
                    check(tall >= SidebarLayout.roomsMinHeight - 2, "\(label): an empty Collaboration Rooms keeps its minimum height (\(Int(tall)) pt, minimum \(Int(SidebarLayout.roomsMinHeight)))")
                    let toggle = shot.first("Show archived")
                    check(toggle.map { $0.frame.minY > bottom } ?? false, "\(label): the whole empty layout fits the window: the card ends (\(Int(bottom)) pt) above Show archived rooms (\(toggle.map { Int($0.frame.minY) } ?? -1) pt), nothing to scroll")
                } else { check(false, "\(label): the card's bottom edge is on screen") }
            }
        }

        // MARK: 1. Jason's path: one agent, no Project, no collaboration rooms.
        do {
            RemoteOpenClawCatalog.records = []
            var chats = Project(); chats.name = "Chats"; chats.folderFreeChats = true; chats.participants = ["codex"]
            var room = Conversation(); room.projectID = chats.id; room.title = "ChatGPT · one on one"; room.focusedAgent = "codex"; room.recipient = "codex"; room.roomMembers = ["codex"]
            room.messages = [Message(author: ReplyScroll.userAuthor, text: "Hello there.", state: "sent", createdAt: at(13, 9)), Message(author: SeatNames.name("codex"), text: "Hi! What are we working on?", state: "completed", createdAt: at(13, 9, 1))]
            room.createdAt = at(13, 9); room.updatedAt = at(13, 9, 1)
            var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.backgroundRoom = false
            let store = try open("jason", workspace: ConversationWorkspace(activeID: room.id, conversations: [room], projects: [chats], preferences: preferences))
            defer { store.shutdown() }
            store.connect()   // the local fixture transport, as the app connects the open chat at launch
            check(wait(8) { !store.connecting && store.seats["codex"]?.state == "connected" }, "jason: the open chat connects (fixture transport, nothing signed in)")
            let before = store.conversations.map(\.id)
            let name = names["codex"] ?? "codex"
            for (label, width, height, theme) in [("jason-midnight-236x900", CGFloat(236), CGFloat(900), midnight), ("jason-midnight-300x740", 300, 740, midnight) /* 650 only "fitted" while the footer hung below the window */,
                                                  ("jason-midnight-350x900", 350, 900, midnight), ("jason-parchment-300x900", 300, 900, parchment)] {
                guard let shot = shoot(store, label, width: width, height: height, theme: theme) else { continue }
                check(shot.first("PROJECTS") != nil && shot.first("Create") != nil, "\(label): PROJECTS and + Create are shown")
                check(shot.all(name).count == 1, "\(label): one row for \(name) (\(shot.all(name).count))")
                check(shot.first("one on one") == nil, "\(label): Silkwire's own title \"ChatGPT · one on one\" is not shown")
                check(!shot.lines.contains { $0.trimmingCharacters(in: .whitespaces) == "Chats" } && shot.first("ROOMS & PROJECTS") == nil && shot.first("No Projects") == nil,
                      "\(label): no separate \"Chats\" layout, no \"ROOMS & PROJECTS\", no \"No Projects yet\"")
                check(width < 300 || shot.first("New room") != nil, "\(label): + New room is shown")
                sections(shot, label, emptyRooms: true)
            }
            check(store.conversations.map(\.id) == before && store.projects.count == 1, "jason: drawing created, merged or moved no rooms or Projects")
        }

        // MARK: 2. Six agents, eight collaboration rooms (the mockup's shape).
        do {
            RemoteOpenClawCatalog.records = []
            let hedy = RemoteOpenClawConnection(name: "Hedy", host: "10.23.42.213", user: "openclaw", localPort: 18790, privateKeyPath: "/synthetic/ssh-key", knownHostsPath: "/synthetic/known-hosts")
            let marie = OpenRouterSeat(name: "Marie", job: "pretend writer", model: "example/writer")
            var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex", "grok", hedy.agent]; project.autoPlaceholder = false; project.expanded = true
            func shared(_ title: String, _ members: [String], _ minutes: Double) -> Conversation {
                var room = Conversation(); room.projectID = project.id; room.title = title; room.roomMembers = members.filter { $0 != hedy.agent }
                if members.contains(hedy.agent) { room.remoteParticipants = [hedy.agent] }
                room.updatedAt = fixed.addingTimeInterval(-minutes * 60); room.createdAt = room.updatedAt; return room
            }
            let rooms = [shared("Group Chat", ["eve", "claude", "codex", "grok"], 1), shared("Design w/ Claude & Eve", ["claude", "eve"], 2),
                         shared("Code Reviews w/ Codex & Hedy", ["codex", hedy.agent], 3), shared("Engineering - Grok & Codex", ["grok", "codex"], 4),
                         shared("YouTube Scripting - Eve, Claude, Hedy", ["eve", "claude", hedy.agent], 5), shared("Video Editing - Eve & Claude", ["eve", "claude"], 6),
                         shared("Launch Checklist", ["eve", "codex"], 7), shared("Weekly Planning", ["claude", "grok"], 8)]
            var marieChat = Conversation(); marieChat.projectID = project.id; marieChat.title = "Marie · one on one"; marieChat.focusedAgent = marie.agent; marieChat.roomMembers = [marie.agent]; marieChat.recipient = marie.agent
            marieChat.updatedAt = fixed.addingTimeInterval(-3600)
            var preferences = WorkspacePreferences(); preferences.openRouterSeats = [marie]; preferences.localOpenClawDisplayName = "Eve"; preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
            let root = base.appendingPathComponent("full").appendingPathComponent("Library")
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            RemoteOpenClawCatalog.records = []; try RemoteOpenClawCatalog.add(hedy, to: root)
            let store = try open("full", workspace: ConversationWorkspace(activeID: rooms[0].id, conversations: rooms + [marieChat], projects: [project], preferences: preferences))
            defer { store.shutdown(); RemoteOpenClawCatalog.records = [] }
            let before = Set(store.conversations.map(\.id))
            let agentNames = ["Eve", "Claude", names["codex"] ?? "codex", names["grok"] ?? "Grok", "Hedy", "Marie"]
            for (label, width, height, theme) in [("full-midnight-300x1150", CGFloat(300), CGFloat(1150), midnight), ("full-midnight-236x1150", 236, 1150, midnight),
                                                  ("full-parchment-300x1150", 300, 1150, parchment), ("full-midnight-300x650", 300, 650, midnight)] {
                guard let shot = shoot(store, label, width: width, height: height, theme: theme) else { continue }
                let tall = height > 1000
                let seen = agentNames.filter { shot.first($0) != nil }
                let seenRooms = rooms.map(\.title).filter { title in shot.words.contains { $0.text.hasPrefix(String(title.prefix(12))) } }
                if tall {
                    check(seen.count == 6, "\(label): all six agents are listed (\(seen))")
                    check(seenRooms.count == 8, "\(label): all eight collaboration rooms are listed (\(seenRooms.count))")
                    check(shot.first("Silkwire") != nil, "\(label): the Project row is shown")
                    sections(shot, label, emptyRooms: false)
                    if let agentsTitle = shot.first("Agents & Rooms"), let roomsTitle = shot.first("Collaboration") {
                        check(roomsTitle.frame.minY - agentsTitle.frame.minY > SidebarLayout.agentsMinHeight + 20, "\(label): with six agents, Agents & Rooms grows past its minimum (\(Int(roomsTitle.frame.minY - agentsTitle.frame.minY)) pt)")
                    }
                } else {
                    check(seenRooms.count < 8 && shot.first("Agents & Rooms") != nil, "\(label): in a short window the list scrolls instead of squeezing: \(seenRooms.count) of 8 rooms on screen, sections at full height")
                }
                check(shot.first("one on one") == nil, "\(label): no generated one-on-one subtitle")
            }
            check(Set(store.conversations.map(\.id)) == before, "full: drawing created, merged or moved no rooms")
        }

        // MARK: 3. Details: same teammate twice, titles, unread, disconnected, shared rooms.
        do {
            RemoteOpenClawCatalog.records = []
            let marie = OpenRouterSeat(name: "Marie", job: "pretend writer", model: "example/writer")
            var project = Project(); project.name = "Booking app"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false; project.expanded = true
            func direct(_ agent: String, _ title: String, created: Date, _ messages: [Message] = []) -> Conversation {
                var room = Conversation(); room.projectID = project.id; room.title = title; room.focusedAgent = agent; room.roomMembers = [agent]; room.recipient = agent
                room.messages = messages; room.createdAt = created; room.updatedAt = messages.last?.createdAt ?? created; return room
            }
            func unread(_ author: String, _ text: String, _ when: Date) -> Message { var m = Message(author: author, text: text, state: "completed", createdAt: when); m.unread = true; return m }
            let eveGenerated = direct("eve", "Eve · one on one", created: at(10, 9), [Message(author: "Eve", text: "eve-first-history", state: "completed", createdAt: at(12, 9))])
            let eveNamed = direct("eve", "Trip ideas", created: at(11, 9), [Message(author: "Eve", text: "eve-trip-history", state: "completed", createdAt: at(12, 8))])
            var question = Message(author: "Claude", text: "Blue or green?", state: "completed", createdAt: at(14, 10))
            question.ask = JasonAsk(question: "Blue or green?", choices: ["Blue", "Green"])
            let claudeChat = direct("claude", "Claude · one on one", created: at(9, 9), [question, unread("Claude", "One more thing.", at(14, 11)), unread("Claude", "And another.", at(14, 12))])
            let marieA = direct(marie.agent, "Marie · one on one", created: at(12, 10), [unread("Marie", "violet", at(12, 10, 5))])
            let marieB = direct(marie.agent, "Marie · one on one", created: at(12, 15), [Message(author: "Marie", text: "amber", state: "completed", createdAt: at(12, 15, 5))])
            let marieC = direct(marie.agent, "Marie", created: at(12, 15), [Message(author: "Marie", text: "teal", state: "completed", createdAt: at(13, 16, 30))])
            let codexChat = direct("codex", "Codex · one on one", created: at(8, 9), [Message(author: SeatNames.name("codex"), text: "codex-history", state: "completed", createdAt: at(13, 9))])
            var breakroom = Conversation(); breakroom.projectID = project.id; breakroom.title = "Breakroom"; breakroom.roomMembers = ["eve", "claude", "codex"]; breakroom.updatedAt = at(13, 8)
            var plans = Conversation(); plans.projectID = project.id; plans.title = "Website plans"; plans.roomMembers = ["claude", "codex"]; plans.updatedAt = at(13, 7)
            var preferences = WorkspacePreferences(); preferences.openRouterSeats = [marie]; preferences.localOpenClawDisplayName = "Eve"; preferences.reduceMotion = true; preferences.backgroundRoom = false
            let all = [codexChat, eveGenerated, eveNamed, claudeChat, marieA, marieB, marieC, breakroom, plans]
            let store = try open("details", workspace: ConversationWorkspace(activeID: codexChat.id, conversations: all, projects: [project], preferences: preferences), offline: ["codex"])
            defer { store.shutdown() }
            let before = Set(store.conversations.map(\.id) + [store.conversation.id])
            store.connect()
            check(wait(8) { !store.connecting && store.seats["codex"]?.state == "disconnected" }, "details: the open chat's teammate (\(names["codex"] ?? "codex")) is disconnected (fixture transport refuses)")
            let codexName = names["codex"] ?? "codex"
            for (label, width, theme) in [("details-midnight-300", CGFloat(300), midnight), ("details-midnight-236", 236, midnight), ("details-parchment-300", 300, parchment)] {
                guard let shot = shoot(store, label, width: width, height: 1000, theme: theme) else { continue }
                // Sidebar build (items 3 and 5, replacing Beta 14's two-line rows): one row per
                // teammate; a second chat nests under them (└), by its own name; a row is one line,
                // with its status and unread count as badges, never a second line.
                let eveRows = shot.words.filter { $0.text.hasPrefix("Eve") }
                let trip = shot.first("Trip ideas"), marieTop = shot.words.first { $0.text.hasPrefix("Marie") }
                check(eveRows.count == 1, "\(label): one row for Eve (\(eveRows.map(\.text)))")
                check(trip.map { t in eveRows.first.map { t.frame.minY > $0.frame.minY } ?? false && marieTop.map { t.frame.minY < $0.frame.minY } ?? false } ?? false,
                      "\(label): Eve's other chat nests under her, named \"Trip ideas\", before Marie's row")
                check(shot.first("Started") == nil, "\(label): no \"Started …\" line on any row")
                let marieLines = shot.words.filter { $0.text.contains("Marie") }.map(\.text)
                check(marieLines.count == 3 && marieLines.contains { $0.hasSuffix("Marie 2") } && marieLines.contains { $0.hasSuffix("Marie 3") } && Set(marieLines).count == 3
                      && !marieLines.contains { $0.contains("...") || $0.contains("…") },
                      "\(label): Marie's row and her two other chats, \"Marie 2\" and \"Marie 3\" in creation order, all read differently, nothing cut off (\(marieLines))")
                check(shot.first("one on one") == nil, "\(label): no \"· one on one\" subtitle anywhere")
                check(shot.first("Waiting on you") == nil && shot.first("2 unread") == nil && shot.first("Unread reply") == nil,
                      "\(label): no second status line (\"Waiting on you\", \"2 unread\", \"Unread reply\" are badges now)")
                let claudeStatus = store.sidebarRoomActivity(store.conversations.first { $0.id == claudeChat.id } ?? claudeChat).steady
                let marieStatus = store.sidebarRoomActivity(store.conversations.first { $0.id == marieA.id } ?? marieA).steady
                check(claudeStatus.light == .waiting && claudeStatus.unreadCount == 2 && claudeStatus.rowSpoken.contains("2 unread replies"),
                      "\(label): Claude's row carries the question and the 2 unread as badges, and says both (\(claudeStatus.rowSpoken))")
                check(marieStatus.unreadCount == 1 && marieStatus.rowSpoken.contains("1 unread reply"), "\(label): Marie's unread chat carries a 1 badge and says it (\(marieStatus.rowSpoken))")
                check(shot.first("Breakroom") != nil && shot.first("Website plans") != nil, "\(label): shared rooms stay listed while \(codexName) is offline")
                if let codex = shot.words.first(where: { $0.text.hasPrefix(codexName) }) {
                    let row = CGRect(x: codex.frame.maxX, y: codex.frame.minY - 6, width: shot.sidebarWidth - codex.frame.maxX - 8, height: codex.frame.height + 14)
                    check(shot.pixels.redCount(row) > 12, "\(label): \(codexName)'s row shows the red disconnected mark (\(shot.pixels.redCount(row)) red px)")
                } else { check(false, "\(label): \(codexName)'s row is on screen") }
                if let eve = shot.words.first(where: { $0.text.hasPrefix("Eve") }) {
                    let row = CGRect(x: eve.frame.maxX, y: eve.frame.minY - 6, width: shot.sidebarWidth - eve.frame.maxX - 8, height: eve.frame.height + 14)
                    check(shot.pixels.redCount(row) < 4, "\(label): a closed chat (Eve's) shows no disconnected mark")
                }
            }
            check(Set(store.conversations.map(\.id) + [store.conversation.id]) == before && store.conversations.count + (store.conversations.contains { $0.id == store.conversation.id } ? 0 : 1) == all.count,
                  "details: no room created, merged or removed (\(all.count) rooms)")
            check(store.conversation.messages.first?.text == "codex-history", "details: the open chat still has its own history")
        }

        // MARK: 4. Folder-free chats plus a Project (fixture; layout only).
        do {
            RemoteOpenClawCatalog.records = []
            var chats = Project(); chats.name = "Chats"; chats.folderFreeChats = true; chats.participants = ["codex"]
            var room = Conversation(); room.projectID = chats.id; room.title = "ChatGPT · one on one"; room.focusedAgent = "codex"; room.recipient = "codex"; room.roomMembers = ["codex"]
            room.messages = [Message(author: ReplyScroll.userAuthor, text: "first-chat-history", state: "sent", createdAt: at(13, 9))]
            var project = Project(); project.name = "Garage"; project.participants = ["codex"]; project.autoPlaceholder = false; project.expanded = true
            var first = Conversation(); first.projectID = project.id; first.title = "Parts list"; first.roomMembers = ["codex"]
            var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.backgroundRoom = false
            let store = try open("both", workspace: ConversationWorkspace(activeID: first.id, conversations: [room, first], projects: [chats, project], preferences: preferences))
            defer { store.shutdown() }
            // Beta 16: the empty Usage corner now says "Usage appears here when you connect your teammates." (two lines
            // at 300 pt), so the corner is about 36 pt taller. At 900 pt the open room sat half under the fold even before;
            // 960 pt keeps both cards and the open room on screen. Nothing in the sidebar rows changed.
            if let shot = shoot(store, "both-midnight-300x960", width: 300, height: 960, theme: midnight) {
                check(shot.all("Agents & Rooms").count == 2 && shot.all("Collaboration").count == 2, "both: the chats card and the Project card have the same two sections")
                // Sidebar build (item 6): every card has a Project row; the folder-free chats' is a
                // default, renameable "My Project" (never "Chats").
                check(shot.first("Garage") != nil && shot.first("My Project") != nil && !shot.lines.contains { $0.trimmingCharacters(in: .whitespaces) == "Chats" },
                      "both: the Project keeps its name; the chats card is \"My Project\"")
                check(shot.first(names["codex"] ?? "codex") != nil && shot.first("Parts list") != nil, "both: the first chat and the Project's room are both listed")
            }
        }

        // Clicks, the •••, the pointer and keyboard focus are checked on screen in a private agent-test
        // copy (handoffs/cc2/sidebar-beta14/onscreen): events posted to this off-screen window never
        // arrive, and keyboard navigation can't be turned on for this process alone.

        try (taken.joined(separator: "\n") + "\n").write(to: shots.appendingPathComponent("pictures.txt"), atomically: true, encoding: .utf8)
        print("Pictures in \(shots.path): \(taken.count)")
        print("SidebarBeta14ShotsTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
