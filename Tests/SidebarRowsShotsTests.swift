import AppKit
import Foundation
import SwiftUI
import Vision

// Eve's sidebar (Dec 7 mockup): one row per saved one-on-one under Agents & Rooms, each with its
// room's own status; shared rooms under Collaboration Rooms; every teammate listed once.
// Pictures from the app's own views with a made-up library, parked off screen. No provider is contacted.

@MainActor private final class SidebarRowsShotsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-sidebar-rows-shots-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Shots fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class SidebarRowsShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct SidebarRowsShotsTests {
    /// A flat picture's pixels, read by point (top-left origin) at its scale.
    struct Pixels {
        let image: CGImage, bytes: [UInt8], scale: CGFloat
        init?(_ image: CGImage, scale: CGFloat) {
            guard let data = image.dataProvider?.data as Data? else { return nil }
            self.image = image; self.bytes = [UInt8](data); self.scale = scale
        }
        var width: Int { image.width }
        var height: Int { image.height }
        func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let p = y * image.bytesPerRow + x * (image.bitsPerPixel / 8)
            return (Int(bytes[p]), Int(bytes[p + 1]), Int(bytes[p + 2]))
        }
        func luma(_ x: Int, _ y: Int) -> Double { let c = rgb(x, y); return 0.2126 * Double(c.0) + 0.7152 * Double(c.1) + 0.0722 * Double(c.2) }
        /// The pixel row of a 1 pt horizontal line crossing column `x` (points) between `from` and `to`
        /// (points): the row that stands out most from the rows 4 px above and below it.
        func lineRow(x: CGFloat, from: CGFloat, to: CGFloat) -> (row: Int, contrast: Double) {
            let px = Int(x * scale)
            var best = (row: -1, contrast: 0.0)
            for y in Int(from * scale)..<min(height - 5, Int(to * scale)) where y >= 5 {
                let here = luma(px, y), around = (luma(px, y - 4) + luma(px, y + 4)) / 2
                if abs(here - around) > best.contrast { best = (y, abs(here - around)) }
            }
            return best
        }
    }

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
        let keep: String? = environment["SILKWIRE_SIDEBAR_ROWS_SHOTS"] ?? environment["SILKWIRE_SOURCE_CHECKOUT"].map { $0 + "/output/sidebar-rows-shots" }
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("sidebar-rows-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? files.removeItem(at: shots) } }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("SidebarRowsShots-" + UUID().uuidString)
        let root = base.appendingPathComponent("Library")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        SetupModel.shared.reload()
        var profile = UserProfile(); profile.preferredName = "Robin"; profile.about = "I run a small bike repair co-op."; profile.shareIntroduction = true
        try AgentBriefing.save(profile)
        TeammateAvatarPictures.folderOverride = root.appendingPathComponent("Teammate Avatars", isDirectory: true)
        TeammateAvatarPictures.shared.forgetCache()
        RemoteOpenClawCatalog.records = []

        var calendar = Calendar.current; calendar.timeZone = .current
        let fixed = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 14, minute: 50))!
        let hedy = RemoteOpenClawConnection(name: "Hedy", host: "10.23.42.213", user: "openclaw", localPort: 18790, privateKeyPath: "/synthetic/ssh-key", knownHostsPath: "/synthetic/known-hosts")
        let marie = OpenRouterSeat(name: "Marie", job: "pretend writer", model: "example/writer")
        var project = Project(); project.name = "Booking app"; project.participants = ["eve", "claude", "codex", "grok", hedy.agent]; project.autoPlaceholder = false; project.expanded = true
        var team = Conversation(); team.projectID = project.id; team.title = "Breakroom"; team.roomMembers = ["eve", "claude", "codex", "grok"]
        var ask = Message(author: ReplyScroll.userAuthor, text: "Can the booking form hold a member's slot while they confirm?", state: "sent", createdAt: fixed.addingTimeInterval(-9 * 60))
        ask.unread = nil
        team.messages = [ask, Message(author: "Claude", text: "Yes. The form keeps the slot for ten minutes while the member confirms.", state: "completed", createdAt: fixed.addingTimeInterval(-8 * 60))]
        team.remoteParticipants = [hedy.agent]
        func direct(_ agent: String, _ title: String, _ minutes: Double, _ messages: [Message]) -> Conversation {
            var room = Conversation(); room.projectID = project.id; room.title = title; room.focusedAgent = agent; room.roomMembers = [agent]; room.recipient = agent
            room.messages = messages; room.updatedAt = fixed.addingTimeInterval(-minutes * 60); return room
        }
        var question = Message(author: "Eve", text: "Which color should the button be?", state: "completed", createdAt: fixed.addingTimeInterval(-600))
        question.ask = JasonAsk(question: "Which color should the button be?", choices: ["Blue", "Green"])
        let eveAsks = direct("eve", "Eve", 10, [question])
        let eveTrips = direct("eve", "Trip ideas", 20, [Message(author: "Eve", text: "Lisbon in May.", state: "completed", createdAt: fixed.addingTimeInterval(-1200))])
        var claudeRoom = direct("claude", "Claude", 30, [Message(author: "Claude", text: "The form is ready.", state: "completed", createdAt: fixed.addingTimeInterval(-1800))]); claudeRoom.unread = true
        let marieA = direct(marie.agent, "Marie", 40, [Message(author: "Marie", text: "violet", state: "completed", createdAt: fixed.addingTimeInterval(-2400))])
        let marieB = direct(marie.agent, "Marie", 50, [Message(author: "Marie", text: "amber", state: "completed", createdAt: fixed.addingTimeInterval(-3000))])
        var design = Conversation(); design.projectID = project.id; design.title = "Website plans"; design.roomMembers = ["claude", "eve"]
        var preferences = WorkspacePreferences(); preferences.openRouterSeats = [marie]; preferences.localOpenClawDisplayName = "Eve"; preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team, design, eveAsks, eveTrips, claudeRoom, marieA, marieB], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        RemoteOpenClawCatalog.records = []; try RemoteOpenClawCatalog.add(hedy, to: root)
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in SidebarRowsShotsTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        check(RemoteOpenClawCatalog.records == [hedy], "Hedy loaded from the library")
        store.usageAttemptedForTesting(at: Date())   // no usage read while on screen

        let defaults = SilkwireDefaults.store
        let savedTheme = defaults.object(forKey: ThemeChoice.storageKey)
        defer { defaults.set(savedTheme, forKey: ThemeChoice.storageKey); ConversationView.sidebarWidthForScreenshots = nil }

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is SidebarRowsShotWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        /// The view flattened onto its window's background.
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
        func read(_ image: CGImage) -> [(text: String, top: CGFloat)] {
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).compactMap { o in o.topCandidates(1).first.map { ($0.string, (1 - o.boundingBox.maxY) * CGFloat(image.height)) } }
        }

        var taken: [String] = []
        let themes: [(name: String, choice: ThemeChoice, appearance: NSAppearance.Name)] = [("midnight", .midnight, .darkAqua), ("parchment", .parchment, .aqua)]
        let roomSize = NSSize(width: 1500, height: 1150)
        for theme in themes {
            for (size, width) in [("narrow", CGFloat(236)), ("wide", CGFloat(350))] {
                let label = "\(theme.name) \(size)"
                let appearance = NSAppearance(named: theme.appearance)
                defaults.set(theme.choice.rawValue, forKey: ThemeChoice.storageKey)
                NSApplication.shared.appearance = appearance
                ConversationView.sidebarWidthForScreenshots = width
                pump(0.6)
                let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.silkwireFixedNow, fixed)))
                host.appearance = appearance
                host.frame = NSRect(origin: .zero, size: roomSize)
                let window = SidebarRowsShotWindow(contentRect: host.bounds, styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.appearance = appearance; window.titlebarAppearsTransparent = true
                window.backgroundColor = SilkwireTheme.windowNSColor
                window.contentView = host
                window.orderFront(nil)   // parked off every screen by AgentTestOffscreen
                for _ in 0..<8 { host.layoutSubtreeIfNeeded(); pump(0.25) }
                defer { window.orderOut(nil); window.contentView = nil; window.close(); pump(0.2) }
                guard let (flat, scale) = flatten(host), let pixels = Pixels(flat, scale: scale) else { check(false, "\(label): picture drawn"); continue }
                let name = "\(theme.name)-\(size)"
                save(flat, name + "-room"); taken.append(name + "-room")

                // Where the sidebar ends: the first column (from 200 pt) whose pixels down the middle
                // change sharply against the one before, i.e. the split's edge.
                var sidebarEdge: CGFloat = 0
                let midRow = Int(450 * scale)
                for x in Int(200 * scale)..<Int(400 * scale) where abs(pixels.luma(x, midRow) - pixels.luma(x - 2, midRow)) > 6 && sidebarEdge == 0 {
                    // Confirm along the height: an edge, not a card's border.
                    let rows = stride(from: Int(150 * scale), to: Int(850 * scale), by: Int(50 * scale))
                    if rows.filter({ abs(pixels.luma(x, $0) - pixels.luma(x - 2, $0)) > 3 }).count >= 8 { sidebarEdge = CGFloat(x) / scale }
                }
                // The split view draws what it is asked for; the edge found can be the card's, 10 pt inside.
                check(abs(sidebarEdge - width) <= 12,
                      "\(label): the sidebar is \(String(format: "%.1f", sidebarEdge)) pt wide (asked for \(Int(width)))")
                let sidebarWidth = sidebarEdge > 0 ? sidebarEdge : width

                guard let sidebarImage = flat.cropping(to: CGRect(x: 0, y: 0, width: sidebarWidth * scale, height: CGFloat(flat.height))) else { continue }
                let words = read(sidebarImage)
                save(sidebarImage, name + "-sidebar"); taken.append(name + "-sidebar")
                let lines = words.map(\.text)
                func count(_ word: String) -> Int { lines.filter { $0.contains(word) }.count }
                print("\(label) reads: \(lines.joined(separator: " | "))")
                check(count("Hedy") == 1, "\(label): Hedy is listed once (\(count("Hedy")))")
                check(count("Marie") == 2, "\(label): two separate Marie chats, two rows (\(count("Marie")))")
                // Sidebar build (item 5): a row is one line; the open question and the unread reply
                // are badges on it ("?" and a count), said in the row's spoken label, not a second line.
                let eveStatus = store.sidebarRoomActivity(store.conversations.first { $0.id == eveAsks.id } ?? eveAsks).steady
                let claudeStatus = store.sidebarRoomActivity(store.conversations.first { $0.id == claudeRoom.id } ?? claudeRoom).steady
                check(eveStatus.light == .waiting && count("Waiting on you") == 0, "\(label): Eve's open question shows on her row as a badge, not a second line (\(eveStatus.rowSpoken))")
                check((claudeStatus.light == .unread || claudeStatus.unreadCount > 0) && claudeStatus.rowSpoken.localizedCaseInsensitiveContains("unread repl") && count("Unread reply") == 0,
                      "\(label): Claude's unread reply shows on his row as a badge, not a second line (\(claudeStatus.rowSpoken))")
                check(count("Trip ideas") == 1, "\(label): a one-on-one with its own title shows it")
                check(count("Agents & Rooms") == 1 && count("Breakroom") == 1 && lines.contains { $0.contains("Collaboration") } && count("Website plans") == 1, "\(label): both sections, shared rooms listed")
            }
        }
        NSApplication.shared.appearance = nil
        try (taken.joined(separator: "\n") + "\n").write(to: shots.appendingPathComponent("pictures.txt"), atomically: true, encoding: .utf8)
        print("Pictures in \(shots.path): \(taken.count)")
        print("SidebarRowsShotsTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
