import AppKit
import Foundation
import SwiftUI
import Vision

// Sidebar build: the real room window's sidebar, drawn by the app's own views in an offscreen
// window over a disposable library, in Midnight, Parchment and Phosphor, at the window size whose
// sidebar is the narrow one. Pictures go to SILKWIRE_SIDEBAR_SHOTS (a temporary folder if unset)
// and are read back with on-device OCR; sizes and order come from the views' accessibility
// frames. Fixture teammates only; nothing is installed, signed in or sent anywhere.
//
//  2  order: oldest on top, unchanged by replies, drafts, writing and selection
//  3  one row per teammate, extra sessions nested under it with └, folding past three;
//     "New chat with …" in the teammate's •••; a room made with one teammate stays a room
//  4  Collaboration Rooms' + in a Project with one teammate: "Another conversation or another
//     teammate?"; its first choice opens that teammate's ••• with "New chat with …" highlighted
//  5  one line per row, fixed heights, badges on the line; the highlight inside the card's border
//     with ••• inside it
//  6  the Project header: "My Project" for the Project Silkwire made; "+ New room" keeps its words

@MainActor fileprivate enum Fixture {
    static var signedIn: Set<String> = ["claude", "codex"]
    static var streaming = "Looking at the sidebar now. First"
}

@MainActor fileprivate final class FixtureTransport: NativeAgentTransport {
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        guard Fixture.signedIn.contains(agent) else { throw nativeFailure("Not signed in on this fixture Mac.") }
        let value = saved ?? ProviderIdentity(id: "fixture-sidebar-\(agent)-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        let handler = eventHandler
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { handler?(.delta(Fixture.streaming)) }
    }
    /// A stopped reply ends its turn, as a provider's does.
    func stop() async throws {
        let handler = eventHandler
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { handler?(.finished(status: "interrupted", message: nil)) }
    }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

fileprivate struct Word { let text: String; let rect: CGRect }
fileprivate struct Shot {
    let words: [Word]
    var text: String { words.map(\.text).joined(separator: " ") }
    func reads(_ phrase: String) -> Bool {
        func plain(_ s: String) -> String { String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
        return plain(text).contains(plain(phrase))
    }
}

private final class SidebarShotWindow: NSWindow {
    var pointer = NSPoint.zero
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
}

/// The picture window as the key and main window of an active app (offscreen, prohibited, it is
/// neither), so clicks reach SwiftUI's buttons as they do in the app. Installed after the window
/// has really become key (before, AppKit takes it for key already and never makes it so).
enum ShotKey {
    nonisolated(unsafe) static weak var window: NSWindow?
    static func install() {
        for (a, b) in [(#selector(getter: NSApplication.keyWindow), #selector(getter: NSApplication.sidebarShots_keyWindow)),
                       (#selector(getter: NSApplication.mainWindow), #selector(getter: NSApplication.sidebarShots_mainWindow)),
                       (#selector(getter: NSApplication.isActive), #selector(getter: NSApplication.sidebarShots_isActive))] {
            guard let o = class_getInstanceMethod(NSApplication.self, a), let r = class_getInstanceMethod(NSApplication.self, b) else { continue }
            method_exchangeImplementations(o, r)
        }
        for (name, test) in [(#selector(getter: NSEvent.mouseLocation), #selector(getter: NSEvent.sidebarShots_mouseLocation)),
                             (#selector(getter: NSEvent.pressedMouseButtons), #selector(getter: NSEvent.sidebarShots_pressedMouseButtons))] {
            guard let original = class_getClassMethod(NSEvent.self, name), let replacement = class_getClassMethod(NSEvent.self, test) else { continue }
            method_exchangeImplementations(original, replacement)
        }
    }
    nonisolated(unsafe) static var screen = NSPoint.zero
    nonisolated(unsafe) static var buttons = 0
}
extension NSApplication {
    @objc var sidebarShots_keyWindow: NSWindow? { ShotKey.window }
    @objc var sidebarShots_mainWindow: NSWindow? { ShotKey.window }
    @objc var sidebarShots_isActive: Bool { ShotKey.window != nil }
}
extension NSEvent {
    @objc class var sidebarShots_mouseLocation: NSPoint { ShotKey.screen }
    @objc class var sidebarShots_pressedMouseButtons: Int { ShotKey.buttons }
}

/// Accessibility elements by identifier or label (SwiftUI builds the tree once a client is said to be there).
@MainActor fileprivate enum AX {
    static func on() { for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) } }
    static func str(_ node: NSObject, _ key: String) -> String? { node.responds(to: NSSelectorFromString(key)) ? node.value(forKey: key) as? String : nil }
    static func children(_ node: NSObject) -> [NSObject] { node.responds(to: NSSelectorFromString("accessibilityChildren")) ? (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : [] }
    static func screenFrame(_ node: NSObject) -> NSRect { node.responds(to: NSSelectorFromString("accessibilityFrame")) ? (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero : .zero }
    static func all(in root: NSObject, _ match: (NSObject) -> Bool) -> [NSObject] {
        var out: [NSObject] = []
        func walk(_ node: NSObject, _ depth: Int) {
            guard depth < 90 else { return }
            if match(node) { out.append(node) }
            for child in children(node) { walk(child, depth + 1) }
        }
        walk(root, 0)
        return out
    }
    static func id(_ node: NSObject) -> String { str(node, "accessibilityIdentifier") ?? "" }
    static func label(_ node: NSObject) -> String { str(node, "accessibilityLabel") ?? "" }
    /// A real click (posted on the app's event queue) at the middle of what VoiceOver reads,
    /// in whichever window shows it: SwiftUI's buttons offer no AXPress offscreen.
    static func press(_ node: NSObject) {
        let screen = screenFrame(node)
        let center = NSPoint(x: screen.midX, y: screen.midY)
        // The topmost window there: a sheet or a popover over the room window.
        let under = NSApp.windows.filter { $0.isVisible && $0.frame.contains(center) }
        guard let window = under.first(where: { $0 !== ShotKey.window }) ?? under.first ?? ShotKey.window else { return }
        let location = window.convertFromScreen(NSRect(origin: center, size: .zero)).origin
        (window as? SidebarShotWindow)?.pointer = location
        ShotKey.screen = center
        func post(_ type: NSEvent.EventType) {
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0) else { return }
            NSApp.postEvent(event, atStart: false)
        }
        // A sheet or a popover is its own window: it is the key one while it is clicked.
        let main = ShotKey.window
        if window !== main { ShotKey.window = window; window.makeKey() }
        post(.mouseMoved); pump(0.05)
        ShotKey.buttons = 1; post(.leftMouseDown); post(.leftMouseUp); pump(0.03); ShotKey.buttons = 0
        pump(0.3)
        if window !== main { ShotKey.window = main }
    }
    static func pump(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
    }
}

@main struct SidebarBuildShotsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) } }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApp.setActivationPolicy(.prohibited)
        func spin(_ n: Int = 3) { AX.pump(Double(n) * 0.1) }
        func wait(_ seconds: Double = 15, _ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline { if condition() { return true }; RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            return condition()
        }
        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("sidebar-shots-" + UUID().uuidString)
        defer { try? files.removeItem(at: base) }
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_SIDEBAR_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? base.appendingPathComponent("Shots")
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        let library = base.appendingPathComponent("Library")
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        SetupModel.folderOverride = library.appendingPathComponent("Setup", isDirectory: true)
        AgentBriefing.folderOverride = library.appendingPathComponent("About You", isDirectory: true)
        UserIdentity.invalidate()
        defer { SetupModel.folderOverride = nil; AgentBriefing.folderOverride = nil }

        // MARK: The disposable library
        var launch = Project(); launch.name = "Launch"; launch.participants = ["claude", "codex"]; launch.autoPlaceholder = false
        var chats = Project(); chats.name = "Chats"; chats.folderFreeChats = true; chats.participants = ["codex"]; chats.autoPlaceholder = false
        let start = Date(timeIntervalSinceNow: -40_000)
        var order = 0
        func made(_ title: String, in project: Project, session agent: String? = nil, members: [String]? = nil) -> Conversation {
            order += 1
            var c = Conversation(); c.projectID = project.id; c.title = title
            c.createdAt = start.addingTimeInterval(Double(order) * 600)
            c.updatedAt = Date(timeIntervalSinceNow: -Double(order) * 60) // newest activity on the oldest: the old order was by this
            if let agent { c.focusedAgent = agent; c.recipient = agent; c.roomMembers = [agent]; c.markSession(with: agent) }
            else { let who = members ?? project.participants; c.roomMembers = who; c.recipient = who.count == 1 ? who[0] : "team"; c.focusedAgent = who.count == 1 ? who[0] : nil; c.markRoom() }
            for index in 0..<2 { c.messages.append(Message(author: index == 0 ? "Jason" : (agent.map { $0 == "claude" ? "Claude" : "Codex" } ?? "Claude"), text: "\(title) message \(index + 1).", state: index == 0 ? "sent" : "completed", createdAt: c.createdAt.addingTimeInterval(Double(index) * 30))) }
            return c
        }
        let team = made("Team conversation", in: launch)
        let claude1 = made("Claude · one on one", in: launch, session: "claude")
        let codex1 = made("Codex · one on one", in: launch, session: "codex")
        var codex2 = made("Codex · one on one", in: launch, session: "codex"); codex2.draft = "A draft that never shows as a line"
        var launchPlan = made("Launch plan", in: launch)
        for i in launchPlan.messages.indices where launchPlan.messages[i].author != "Jason" { launchPlan.messages[i].unread = true }
        launchPlan.messages.append({ var m = Message(author: "Codex", text: "Launch plan, second reply.", state: "completed"); m.unread = true; return m }())
        let codex3 = made("Pricing notes", in: launch, session: "codex")
        let codex4 = made("Codex · one on one", in: launch, session: "codex")
        let codexOnly = made("Codex review room", in: launch, members: ["codex"])
        let codex5 = made("Codex · one on one", in: launch, session: "codex")
        var website = made("Website build", in: launch)
        var question = Message(author: "Claude", text: "Ready?", state: "completed"); question.ask = JasonAsk(question: "Ship the website?", choices: ["Ship it", "Wait"], askerID: "claude")
        website.messages.append(question)
        let claude2 = made("Claude · one on one", in: launch, session: "claude")
        let chatsCodex = made("Codex · one on one", in: chats, session: "codex")
        let rooms = [team, claude1, codex1, codex2, launchPlan, codex3, codex4, codexOnly, codex5, website, claude2, chatsCodex]
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.completionChime = false; preferences.grok.created = false
        var workspace = ConversationWorkspace(activeID: claude1.id, conversations: rooms.shuffled(), projects: [launch, chats], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: library)
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in FixtureTransport(agent) }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        check(store.storageError == nil, "the disposable library opens")
        // Claude is writing in the open session (a fixture reply that keeps streaming).
        store.connect()
        check(wait(20) { store.seats["claude"]?.state == "connected" }, "the fixture teammate connects")
        store.setDraft("How does the sidebar look?", for: claude1.id)
        store.send()
        check(wait(20) { store.conversation.messages.contains { $0.state == "streaming" } }, "Claude is writing in the open session (fixture)")

        let defaults = SilkwireDefaults.store
        let keys = ["silo.deck.v1", ThemeChoice.storageKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.removeObject(forKey: "silo.deck.v1")

        var taken: [String] = []
        func bitmap(_ view: NSView) -> NSBitmapImageRep? {
            view.layoutSubtreeIfNeeded(); view.display()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
            view.cacheDisplay(in: view.bounds, to: rep)
            return rep
        }
        func capture(_ name: String, _ view: NSView, crop: CGRect? = nil) -> Shot {
            guard let rep = bitmap(view), var image = rep.cgImage else { return Shot(words: []) }
            var size = view.bounds.size
            if let crop {
                let scale = CGFloat(image.width) / view.bounds.width
                let top = view.isFlipped ? crop.minY : view.bounds.height - crop.maxY
                if let part = image.cropping(to: CGRect(x: crop.minX * scale, y: top * scale, width: crop.width * scale, height: crop.height * scale)) { image = part; size = crop.size }
            }
            if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? png.write(to: shots.appendingPathComponent(name + ".png")) }
            taken.append(name + ".png")
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            let words = (request.results ?? []).compactMap { observation -> Word? in
                guard let text = observation.topCandidates(1).first?.string else { return nil }
                let box = observation.boundingBox
                return Word(text: text, rect: CGRect(x: box.minX * size.width, y: (1 - box.maxY) * size.height, width: box.width * size.width, height: box.height * size.height))
            }
            print("SHOT \(name).png \(image.width)x\(image.height) px; read: \(words.map(\.text).joined(separator: " | ").prefix(500))")
            return Shot(words: words)
        }
        func setTheme(_ theme: ThemeChoice, _ window: NSWindow) {
            defaults.set(theme.rawValue, forKey: ThemeChoice.storageKey)
            AppearanceFollow.shared.applySaved()
            window.appearance = NSAppearance(named: theme == .parchment ? .aqua : .darkAqua); NSApp.appearance = window.appearance
            window.titlebarAppearsTransparent = true
            window.backgroundColor = SilkwireTheme.windowNSColor
            spin(5)
        }
        AX.on()

        let size = CGSize(width: 1180, height: 1200)
        let window = SidebarShotWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil); window.makeKey()
        ShotKey.window = window
        ShotKey.install()
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        for theme in [ThemeChoice.midnight, .parchment, .phosphor] {
            let hosting = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, theme == .parchment ? .light : .dark)))
            hosting.frame = CGRect(origin: .zero, size: size)
            window.contentView = hosting
            setTheme(theme, window)
            hosting.appearance = window.appearance
            spin(10)
            let t = theme.title
            func local(_ node: NSObject) -> NSRect { hosting.convert(window.convertFromScreen(AX.screenFrame(node)), from: nil) }
            func element(_ id: String) -> NSObject? { AX.all(in: hosting) { AX.id($0) == id }.first }
            func rowFrame(_ room: Conversation) -> NSRect? { element("sidebar.room." + room.id.uuidString).map(local) }
            func sidebarCrop() -> CGRect {
                let cards = AX.all(in: hosting) { AX.id($0).hasPrefix("sidebar.agents.") || AX.id($0).hasPrefix("sidebar.rooms.") }.map(local)
                func split(_ view: NSView) -> NSSplitView? { (view as? NSSplitView) ?? view.subviews.lazy.compactMap { split($0) }.first }
                // The sidebar's own width; it was a fixed 264 while the sidebar opened at 256.
                let right = cards.map { $0.maxX + 14 }.max() ?? split(hosting)?.arrangedSubviews.first?.frame.width ?? SidebarLayout.openingWidth
                return CGRect(x: 0, y: 0, width: min(right, SidebarLayout.maximumWidth), height: size.height)
            }
            let sidebar = sidebarCrop()
            print("MEASURE \(t): sidebar \(Int(sidebar.width)) pt wide")

            // MARK: 2. Order
            let collab = [team, launchPlan, codexOnly, website].compactMap(rowFrame)
            let ordered = collab.count == 4 && zip(collab, collab.dropFirst()).allSatisfy { a, b in hosting.isFlipped ? a.minY < b.minY : a.minY > b.minY }
            check(ordered, "item 2, \(t): Collaboration Rooms are oldest on top, in creation order (Team, Launch plan, Codex review room, Website build)")
            let agentRows = [claude1, codex1].compactMap(rowFrame)
            check(agentRows.count == 2 && (hosting.isFlipped ? agentRows[0].minY < agentRows[1].minY : agentRows[0].minY > agentRows[1].minY),
                  "item 2/3, \(t): Claude's row (first session made first) is above Codex's")
            check(rowFrame(codexOnly) != nil && element("sidebar.room." + codexOnly.id.uuidString).map { AX.label($0).hasPrefix("Codex review room") } == true,
                  "item 3, \(t): the room made with only Codex is under Collaboration Rooms, by its room name")

            // MARK: 3. Nesting
            let claudeNest = rowFrame(claude2)
            check(claudeNest != nil && element("sidebar.room." + claude2.id.uuidString).map { AX.label($0).hasPrefix("Claude 2") } == true,
                  "item 3, \(t): Claude's second session nests under Claude as “Claude 2”")
            let folded = [codex2, codex3, codex4, codex5].filter { rowFrame($0) != nil }
            check(folded.isEmpty && element("sidebar.nestToggle.codex") != nil, "item 3, \(t): Codex's four other sessions fold under a chevron (more than three)")
            let shot = capture("sidebar-\(theme.rawValue)-1-overview", hosting, crop: sidebar)
            check(shot.reads("Agents & Rooms") && shot.reads("Collaboration Rooms"), "\(t): both section headings are drawn")
            check(shot.reads("New room"), "item 6, \(t): “+ New room” keeps its words at this width (\(Int(sidebar.width)) pt)")
            check(shot.reads("Launch") && shot.reads("My Project"), "item 6, \(t): the Project headers: “Launch”, and “My Project” for the Project Silkwire made")
            check(!shot.reads("Started") && !shot.reads("Draft"), "item 3/5, \(t): no “Started …” or “Draft” line")
            if let button = element("sidebar.newRoom." + launch.id.uuidString).map(local) {
                check(button.maxX <= sidebar.width - 2 && button.width >= 60, "item 6, \(t): “+ New room” sits whole inside the sidebar (\(Int(button.minX))–\(Int(button.maxX)) pt)")
            } else { check(false, "item 6, \(t): the New room button is in the sidebar") }

            // MARK: 5. One line, fixed heights, badges, the highlight
            let heights = [team, launchPlan, codexOnly, website].compactMap(rowFrame).map { Int($0.height.rounded()) }
            check(Set(heights).count == 1, "item 5, \(t): every Collaboration Rooms row is the same height, badges or not (\(heights))")
            let agentHeights = [claude1, codex1, chatsCodex].compactMap(rowFrame).map { Int($0.height.rounded()) }
            check(Set(agentHeights).count == 1, "item 5, \(t): every teammate row is the same height, writing or not (\(agentHeights))")
            let launchLabel = element("sidebar.room." + launchPlan.id.uuidString).map(AX.label) ?? ""
            check(launchLabel.contains("2 unread replies") && launchLabel.components(separatedBy: "nread").count == 2, "item 5, \(t): Launch plan's unread replies show as a badge on its line (\(launchLabel))")
            let claudeLabel = element("sidebar.room." + claude1.id.uuidString).map(AX.label) ?? ""
            check(claudeLabel.contains("selected"), "item 5, \(t): the open session's row is selected (\(claudeLabel))")
            if let row = rowFrame(claude1), let menu = element("sidebar.agentMenu." + claude1.id.uuidString).map(local), let rep = bitmap(hosting) {
                let scale = CGFloat(rep.pixelsWide) / hosting.bounds.width
                func color(_ x: CGFloat, _ y: CGFloat) -> NSColor? {
                    let row = hosting.isFlipped ? y : hosting.bounds.height - y
                    return rep.colorAt(x: Int(x * scale), y: Int(row * scale))?.usingColorSpace(.deviceRGB)
                }
                func same(_ a: NSColor?, _ b: NSColor?) -> Bool {
                    guard let a, let b else { return false }
                    return abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent) < 0.06
                }
                // A line 4 pt inside the highlight's top edge, clear of the avatar and the text.
                let y = hosting.isFlipped ? row.minY + 4 : row.maxY - 4
                let inside = color(row.midX, y)
                let step = 1 / scale
                var left = row.midX, right = row.midX
                while left > 0, same(color(left - step, y), inside) { left -= step }
                while right < sidebar.width, same(color(right + step, y), inside) { right += step }
                // Past the highlight's outline: the card's own fill, up to the card's border line.
                func gap(from edge: CGFloat, _ direction: CGFloat) -> CGFloat {
                    var x = edge + direction * 3 // past the highlight's 1 pt outline and its edge pixel
                    let fill = color(x, y)
                    var distance: CGFloat = 3
                    while distance < 40, same(color(x + direction * step, y), fill) { x += direction * step; distance += step }
                    return distance
                }
                let leftGap = gap(from: left, -1), rightGap = gap(from: right, 1)
                print("MEASURE \(t): highlight \(String(format: "%.1f", left))–\(String(format: "%.1f", right)) pt; to the card's border \(String(format: "%.1f", leftGap)) and \(String(format: "%.1f", rightGap)) pt; ••• \(Int(menu.minX))–\(Int(menu.maxX))")
                check(leftGap >= 3 && leftGap < 40 && rightGap >= 3 && rightGap < 40, "item 5, \(t): the selection sits inside the card's border, inset on both sides (\(Int(leftGap)) and \(Int(rightGap)) pt)")
                check(right >= menu.maxX - 1 && left <= menu.minX, "item 5, \(t): ••• sits inside the highlight")
            } else { check(false, "item 5, \(t): the selected row and its ••• are found") }

            // ••• lines up down the card: teammates' and rooms' alike.
            let menus = [element("sidebar.agentMenu." + claude1.id.uuidString), element("sidebar.roomMenu." + claude2.id.uuidString), element("sidebar.roomMenu." + team.id.uuidString), element("sidebar.roomMenu." + website.id.uuidString)].map { $0.map(local) }
            let columns = menus.compactMap { $0?.midX }
            print("MEASURE \(t): ••• centers \(columns.map { String(format: "%.1f", $0) }) (Claude, Claude 2, Team conversation, Website build); rows \([claude1, claude2, team].compactMap(rowFrame).map { "\(Int($0.minX))–\(Int($0.maxX))" })")
            check(columns.count == 4 && (columns.max()! - columns.min()!) <= 1, "item 5, \(t): every row's ••• is in one column")

            // MARK: 2. Activity never moves a row
            // Drafts in two rooms while Claude's reply keeps streaming in the open session.
            store.setDraft("A new draft in Website build (\(t))", for: website.id)
            store.setDraft("A new draft in the team room (\(t))", for: team.id)
            spin(6)
            let after = [team, launchPlan, codexOnly, website].compactMap(rowFrame)
            check(after.map { Int($0.minY) } == collab.map { Int($0.minY) }, "item 2, \(t): new drafts and a streaming reply move no row (\(after.map { Int($0.minY) }))")

            // MARK: 3. Unfold the nest
            if let toggle = element("sidebar.nestToggle.codex") {
                AX.press(toggle); spin(6)
                let open = [codex2, codex3, codex4, codex5].compactMap(rowFrame)
                let labels = [codex2, codex3, codex4, codex5].compactMap { element("sidebar.room." + $0.id.uuidString).map(AX.label) }
                check(open.count == 4 && labels.map { $0.components(separatedBy: ",").first ?? "" } == ["Codex 2", "Pricing notes", "Codex 4", "Codex 5"],
                      "item 3, \(t): unfolded, Codex's sessions nest in creation order, named by room (\(labels.map { $0.components(separatedBy: ",").first ?? "" }))")
                let nestHeights = open.map { Int($0.height.rounded()) }
                check(Set(nestHeights).count == 1, "item 5, \(t): nested rows are one height (\(nestHeights))")
                _ = capture("sidebar-\(theme.rawValue)-2-nest-open", hosting, crop: sidebar)
                AX.press(toggle); spin(4)
            } else { check(false, "item 3, \(t): Codex's chevron is found") }

            // MARK: 4. One teammate: the short choice (used once, in the last theme: it stops
            // Claude's reply, which the other themes' pictures show writing)
            if theme == .phosphor {
                // Rooms can't be made while a reply is running: stop Claude's fixture reply first.
                store.stop()
                check(wait(10) { store.canChangeConversation }, "item 4: Claude's reply is stopped, so new rooms can be made")
                spin(6)
                if let plus = element("sidebar.newRoom." + chats.id.uuidString) {
                    AX.press(plus); spin(8)
                    let sheet = window.attachedSheet ?? NSApp.windows.first { $0 !== window && $0.isVisible && $0.contentView?.subviews.isEmpty == false && $0.className.contains("Sheet") }
                    if let sheet, let content = sheet.contentView {
                        // The window's own frame view, so the sheet's background is in the picture.
                        let modal = capture("sidebar-\(theme.rawValue)-4-one-teammate", content.superview ?? content)
                        check(modal.reads("Another conversation or another teammate?") && modal.reads("Another chat with Codex") && modal.reads("Add a teammate, then choose who joins each room") && modal.reads("Add a teammate") && modal.reads("Close"),
                              "item 4: the one-teammate choice, with its two ways on and Close")
                        check(!store.newConversationPresented, "item 4: the unfinishable New Room form is not opened")
                        if let another = AX.all(in: content, { AX.id($0) == "oneTeammate.anotherChat" }).first {
                            AX.press(another)
                            check(wait(4) { window.attachedSheet == nil }, "item 4: Another chat with Codex closes the choice")
                            spin(10)
                            let popover = NSApp.windows.first { $0.isVisible && $0.className.contains("Popover") }
                            if let popover, let pop = popover.contentView {
                                let menu = capture("sidebar-\(theme.rawValue)-4b-new-chat-highlighted", pop.superview ?? pop)
                                // The menu's own identifier covers its buttons', so the button is found by what it says.
                                let newChat = AX.all(in: pop) { AX.label($0) == "New chat with Codex" }.first
                                check(menu.reads("New chat with Codex") && newChat != nil, "item 4: …and opens Codex's ••• with “New chat with Codex” in it")
                                let traits = newChat.flatMap { $0.responds(to: NSSelectorFromString("isAccessibilitySelected")) ? $0.value(forKey: "accessibilitySelected") as? Bool : nil }
                                check(traits == true, "item 4: …highlighted, so the real control shows")
                                let before = Set(store.conversations.map(\.id) + [store.conversation.id])
                                if let newChat {
                                    AX.press(newChat); spin(10)
                                    check(store.conversation.projectID == chats.id && store.conversation.sessionAgent == "codex" && store.conversation.title == "Codex 2",
                                          "item 3: New chat with Codex makes a session in that Project, named “Codex 2”, and opens it (\(store.conversation.title))")
                                    let after = Set(store.conversations.map(\.id) + [store.conversation.id])
                                    check(after.subtracting(before) == [store.conversation.id], "item 3: …one new session, the one opened")
                                    _ = capture("sidebar-\(theme.rawValue)-3-new-chat-made", hosting, crop: sidebarCrop())
                                    check(element("sidebar.room." + store.conversation.id.uuidString).map(AX.label)?.contains("selected") == true, "item 3: …the new session is shown, nested and selected")
                                }
                            } else { check(false, "item 4: Codex's ••• opened (popover)") }
                        } else { check(false, "item 4: Another chat with Codex is found") }
                    } else {
                        check(false, "item 4: the one-teammate choice opened")
                    }
                } else { check(false, "item 4: Collaboration Rooms' + in the one-teammate Project is found") }
                spin(6)
                // Close changes nothing. Add a teammate… goes to Settings › Teammates on Add a
                // teammate, and room setup comes back by itself once someone new is connected.
                func openChoice() -> NSWindow? {
                    guard let plus = element("sidebar.newRoom." + chats.id.uuidString) else { return nil }
                    AX.press(plus); spin(8)
                    return window.attachedSheet
                }
                let roomsBefore = Set(store.conversations.map(\.id) + [store.conversation.id])
                if let sheet = openChoice(), let content = sheet.contentView, let close = AX.all(in: content, { AX.label($0) == "Close" }).first {
                    AX.press(close)
                    check(wait(4) { window.attachedSheet == nil } && !store.newConversationPresented && Set(store.conversations.map(\.id) + [store.conversation.id]) == roomsBefore,
                          "item 4: Close closes the choice and changes nothing")
                } else { check(false, "item 4: the choice's Close is found") }
                spin(6)
                let navigation = SettingsNavigation.shared
                if let sheet = openChoice(), let content = sheet.contentView, let add = AX.all(in: content, { AX.id($0) == "oneTeammate.addTeammate" }).first {
                    AX.press(add)
                    check(wait(4) { window.attachedSheet == nil } && navigation.section == .teammates && navigation.addTeammatePending,
                          "item 4: Add a teammate… closes the choice and asks for Settings › Teammates on Add a teammate")
                    spin(4)
                    check(!store.newConversationPresented, "item 4: …room setup waits while nobody new is connected")
                    navigation.addTeammatePending = false   // Settings isn't on screen here to take it
                    store.connectionDetails = [ConnectionDetail(agent: "claude", installed: true, signedIn: true, account: "Fixture account (test data)", model: "fixture-model", effort: "", speed: "",
                                                                permissions: "", usage: [], models: [], checkedAt: Date(), accountStatus: .confirmed)]
                    check(wait(4) { store.newConversationPresented }, "item 4: …once a new teammate (Claude) is connected, room setup comes back by itself: New Room opens")
                    store.newConversationPresented = false; store.connectionDetails = []; spin(6)
                } else { check(false, "item 4: Add a teammate… is found") }
                // A Project with two teammates: + opens New Room as before.
                if let plus = element("sidebar.newRoom." + launch.id.uuidString) {
                    AX.press(plus)
                    check(wait(4) { store.newConversationPresented }, "item 4: with two teammates, + opens New Room")
                    store.newConversationPresented = false; spin(6)
                }
            }
            check(window.frame.maxX < 0 || window.frame.maxY < 0, "\(t): the picture window stayed offscreen")
            window.contentView = nil; spin(2)
        }
        print("Pictures (\(taken.count)) in \(shots.path): \(taken.joined(separator: ", "))")
        print("SidebarBuildShotsTests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
