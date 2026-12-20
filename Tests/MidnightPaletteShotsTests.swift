import AppKit
import Foundation
import SwiftUI

// Midnight blue (Jason, Nov 29): before/after pictures of every Midnight surface, plus the
// same surfaces in Parchment and in Light. Light is Match my Mac on a light Mac. This machine
// runs dark, so that theme sets AppleInterfaceStyle to Light in the volatile argument domain
// (nothing is written to a defaults file) and gives the app the light appearance.
// Written only against APIs 237403a also has, so the same file draws the "before" pictures
// there. Synthetic library and fixture connector reports; no provider is contacted.
//
// Each picture is the whole offscreen window: its title bar and the window's own background
// are in the picture, so a page that leaves the system's grey showing is caught.
//
// Checks (the after state):
//   - Midnight: the largest flat area of every picture is a color from the Midnight palette,
//     never a neutral charcoal grey (r = g = b).
//   - Midnight Settings: the page behind the content is the palette's page color on every page.
//   - Parchment and Light (with SILKWIRE_MIDNIGHT_BEFORE=<237403a's pictures>): every picture is
//     pixel-for-pixel the same as 237403a's. The sidebar's walking spider is the one part left out:
//     her pose follows the clock, so it differs between any two runs.
// Capture goes through the window's color space, so a color may land 1 step off per channel (±1).
// SILKWIRE_MIDNIGHT_SHOTS=<folder> keeps the PNGs; otherwise they go to a temporary folder.

@MainActor private final class MidnightShotsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-midnight-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Shots fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class MidnightShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct MidnightPaletteShotsTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        // A steady text caret, so a blink can't make two runs' pictures differ.
        // (The argument domain is volatile: nothing is written to any defaults file. It stays on the
        // standard object because AppKit reads it there; test isolation keeps every saved preference private.)
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["NSTextInsertionPointBlinkPeriodOn"] = 1_000_000; arguments["NSTextInsertionPointBlinkPeriodOff"] = 0
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        let files = FileManager.default
        let keep = ProcessInfo.processInfo.environment["SILKWIRE_MIDNIGHT_SHOTS"]
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? files.temporaryDirectory.appendingPathComponent("midnight-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? files.removeItem(at: shots) } }
        let base = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("MidnightPaletteShots-" + UUID().uuidString)
        let root = base.appendingPathComponent("Library")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        SetupModel.shared.reload()

        // MARK: Synthetic library: the Silkwire Project, Collaboration and four one-on-ones.
        let now = Date()
        // Fixed message times, so before and after pictures can be compared pixel for pixel.
        let morning = Date(timeIntervalSinceReferenceDate: 816_879_600)
        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex", "grok"]; project.autoPlaceholder = false
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"
        team.createdAt = morning; team.updatedAt = morning.addingTimeInterval(900)
        team.messages = [
            Message(author: "Jason", text: "Morning. Where does the plan for rooms stand, and is there a page a new person can start from?", state: "sent", createdAt: morning.addingTimeInterval(0)),
            Message(author: "Claude", text: "The rooms plan is item 3 on Future. Two rooms side by side come first, then three.", state: "completed", createdAt: morning.addingTimeInterval(300)),
            Message(author: "Eve", text: "I tidied the Start here page this morning. It answers what Silkwire is, what to try today and where it's going.", state: "completed", createdAt: morning.addingTimeInterval(600)),
            Message(author: "Codex", text: "Checked the build: 12 of 12 room checks pass. Nothing is merged or installed.", state: "completed", createdAt: morning.addingTimeInterval(900))
        ]
        team.draft = "Eve, can you check this against what we promised on Future?"
        var rooms = [team]
        for (index, (agent, title)) in [("claude", "Claude"), ("eve", "Eve"), ("codex", "Codex"), ("grok", "Grok")].enumerated() {
            // Fixed, distinct dates: the sidebar orders rooms by them.
            var room = Conversation(); room.projectID = project.id; room.title = title
            room.createdAt = morning.addingTimeInterval(Double(-3600 * (index + 1))); room.updatedAt = room.createdAt
            room.focusedAgent = agent; room.recipient = agent; room.roomMembers = [agent]
            rooms.append(room)
        }
        // One Alexandria page, saved at the fixed morning so its "edited" line is the same in every run.
        let startHere = UUID()
        var pages: [LibraryPage] = []
        let pageSave = Alexandria.save(&pages, id: startHere, section: LibrarySection.shared.rawValue, title: "Silkwire: what we've built and where it's going", body: """
        Silkwire is a Mac app where a small team of Super Intelligence teammates works with you in rooms.

        ## How a piece of work moves

        Every Workbench card goes Idea, Ready, Building, Review, Ready for you, Installed. A teammate builds in a private copy; nothing is merged or installed until you say so.

        ## Who's on the team

        Eve runs the room workflow. Claude and Codex write and review code. Grok joins for second opinions.

        > Describe what you want in your own words. Silkwire helps you make it real.
        """, author: ReplyScroll.userAuthor, baseRevision: nil, now: morning)
        guard case .saved = pageSave else { throw nativeFailure("fixture page did not save: \(pageSave)") }
        project.library = pages
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: team.id, conversations: rooms, projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in MidnightShotsTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        print("Alexandria fixture: \(store.libraryPages.count) page(s); the page is there: \(store.libraryPages.contains { $0.id == startHere })")

        // Workbench cards (synthetic).
        let file = FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project.id)
        _ = try file.update { board in
            for (id, title, status) in [("F000001", "Make Workbench roomier", FeatureStatus.building), ("F000002", "Search never opens on its own", .review), ("F000003", "Stop button keeps the draft", .ready)] {
                var item = FeatureItem(id: id, title: title, description: "What to build: the room underneath keeps its width, its scroll spot and its draft.",
                                       acceptanceCriteria: ["The room keeps its width", "The draft survives"], status: status, owner: "claude", priority: .normal, originRoomID: team.id)
                item.sendTo = "claude"
                board.record(item, replacing: nil, actor: "Jason", roomID: team.id, reason: "Created the card", at: morning.addingTimeInterval(-7200))
            }
            board.nextID = 4
        }
        let presenter = WorkbenchPresenter.shared
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("app.silkwire.tests.midnight-shots." + UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        presenter.pasteboard = pasteboard
        presenter.refresh(store)
        AgentTestWorkbench.recording = true

        // Fixture connector reports (test data, never real accounts): Hedy's account can't be
        // checked (an error marker) and Eve is quiet for 12 minutes (a warning).
        let hedy = RemoteOpenClawConnection(name: "Hedy", host: "", user: "", localPort: 0, privateKeyPath: "", knownHostsPath: "", personalEndpoint: "wss://hedy.synthetic.invalid/")
        RemoteOpenClawCatalog.records = [hedy]
        defer { RemoteOpenClawCatalog.records = [] }
        func detail(_ agent: String, model: String, status: ConnectorStatus = .confirmed) -> ConnectionDetail {
            ConnectionDetail(agent: agent, installed: true, signedIn: status == .confirmed, account: "Fixture account (test data)", model: model, effort: "", speed: "",
                             permissions: "Trusted Staging: private edits, builds and tests", usage: [], models: [], checkedAt: morning, accountStatus: status)
        }
        /// The main window runs the app's own account check (against the fake transports, which refuse)
        /// and the seats age with the clock; this puts the fixture back right before every picture, so
        /// two runs draw the same words. No check time is set, so no wall-clock time is drawn.
        func fixtureAccounts() {
            let now = Date()
            store.connectionDetails = [detail("eve", model: "fixture-gateway-model"), detail("claude", model: "fixture-claude-model"), detail("codex", model: "fixture-codex-model"),
                                       detail("grok", model: "helper default, not reported"), detail(hedy.agent, model: "", status: .signedOut)]
            store.connectionsCheckedAt = nil
            store.seats["eve"] = Seat(state: "connected", message: "Connected", active: true, activity: "Replying", startedAt: now.addingTimeInterval(-14 * 60), lastEventAt: now.addingTimeInterval(-12 * 60))
            store.seats["claude"] = Seat(state: "connected", message: "Connected")
            store.seats["codex"] = Seat(state: "connected", message: "Connected")
            store.seats["grok"] = Seat(state: "connected", message: "Connected")
        }
        fixtureAccounts()
        UnifiedSettingsView.revisionForScreenshots = "237403a"

        let defaults = SilkwireDefaults.store
        let keys = ["silo.deck.v1", "room.width.v1", "silo.width", "alexandria.mode", "alexandria.readerWidth", "alexandria.placement", "alexandria.drafts", WorkbenchLayout.widthKey, ThemeChoice.storageKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.set(SiloNavigator.encode(.init(openIDs: [team.id], focusedID: team.id)), forKey: "silo.deck.v1")
        defaults.set(600.0, forKey: "room.width.v1"); defaults.set(600.0, forKey: "silo.width")
        defaults.set("dock", forKey: "alexandria.mode")
        for key in ["alexandria.readerWidth", "alexandria.placement", "alexandria.drafts"] { defaults.removeObject(forKey: key) }
        defaults.set(Double(WorkbenchLayout.defaultPanelWidth), forKey: WorkbenchLayout.widthKey)

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is MidnightShotWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        struct Picture { let name: String; let width: Int; let height: Int; let pixels: [UInt32] }
        /// The whole window (title bar and window background included), at 2x.
        /// contentOnly: a sheet (setup) has no title bar of its own, so only its content is pictured.
        func capture(_ window: NSWindow, _ name: String, contentOnly: Bool = false) throws -> Picture? {
            guard let frameView = contentOnly ? window.contentView : window.contentView?.superview else { return nil }
            frameView.layoutSubtreeIfNeeded(); frameView.display()
            guard let bitmap = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return nil }
            frameView.cacheDisplay(in: frameView.bounds, to: bitmap)
            guard let image = bitmap.cgImage else { return nil }
            // Flatten onto the window's own background color, as the screen does.
            let width = image.width, height = image.height
            var pixels = [UInt32](repeating: 0, count: width * height)
            let ok: Bool = pixels.withUnsafeMutableBytes { raw in
                guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
                var background = NSColor.windowBackgroundColor.cgColor
                window.effectiveAppearance.performAsCurrentDrawingAppearance { background = (window.backgroundColor ?? .windowBackgroundColor).usingColorSpace(.sRGB)?.cgColor ?? background }
                context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                if let flat = context.makeImage(), let png = NSBitmapImageRep(cgImage: flat).representation(using: .png, properties: [:]) {
                    try? png.write(to: shots.appendingPathComponent(name + ".png"))
                }
                return true
            }
            return ok ? Picture(name: name, width: width, height: height, pixels: pixels) : nil
        }
        func rgb(_ value: UInt32) -> (Int, Int, Int) {
            // byteOrder32Big + noneSkipLast: bytes R, G, B, X in memory; read back little-endian.
            let v = UInt32(bigEndian: value)
            return (Int((v >> 24) & 0xff), Int((v >> 16) & 0xff), Int((v >> 8) & 0xff))
        }
        func hex(_ c: (Int, Int, Int)) -> String { String(format: "#%02x%02x%02x", c.0, c.1, c.2) }
        /// The largest flat area: the most common color.
        func dominant(_ picture: Picture, inside rect: (x: Double, y: Double, w: Double, h: Double) = (0, 0, 1, 1)) -> (Int, Int, Int) {
            var counts: [UInt32: Int] = [:]
            let x0 = Int(Double(picture.width) * rect.x), y0 = Int(Double(picture.height) * rect.y)
            let x1 = Int(Double(picture.width) * (rect.x + rect.w)), y1 = Int(Double(picture.height) * (rect.y + rect.h))
            for y in stride(from: y0, to: y1, by: 2) { for x in stride(from: x0, to: x1, by: 2) { counts[picture.pixels[y * picture.width + x], default: 0] += 1 } }
            return rgb(counts.max { $0.value < $1.value }?.key ?? 0)
        }
        func neutral(_ c: (Int, Int, Int)) -> Bool { abs(c.0 - c.1) <= 2 && abs(c.1 - c.2) <= 2 && abs(c.0 - c.2) <= 2 }
        var midnight: [Picture] = []
        var midnightSettings: [Picture] = []
        var report: [String] = ["picture\tdominant\tsettings-page"]

        // MARK: Comparing a Parchment or Light picture with 237403a's
        let beforeFolder = ProcessInfo.processInfo.environment["SILKWIRE_MIDNIGHT_BEFORE"]
        var retakes: [String: Int] = [:]
        /// Differing bytes between two pictures of the same surface (-1: missing or a different size).
        func compare(_ first: URL, _ second: URL, _ name: String) -> Int {
            guard let aData = try? Data(contentsOf: first), let a = NSBitmapImageRep(data: aData),
                  let bData = try? Data(contentsOf: second), let b = NSBitmapImageRep(data: bData) else { return -1 }
            // The walking spider's strip in the room sidebar (points 0...260 × 40...95), main window only.
            let spider = !name.contains("-settings-") && !name.contains("onboarding") ? (x0: 0, x1: 520, y0: 80, y1: 190) : (x0: 0, x1: 0, y0: 0, y1: 0)
            /// Differing bytes; the Settings sidebar (left 236 pt) may be compared shifted by dy pixels.
            func countDiffering(sidebarShift dy: Int) -> Int {
                guard a.pixelsWide == b.pixelsWide && a.pixelsHigh == b.pixelsHigh, let pa = a.bitmapData, let pb = b.bitmapData, a.bytesPerRow == b.bytesPerRow else { return -1 }
                let bpp = a.bitsPerPixel / 8, sidebarEdge = name.contains("-settings-") ? 472 : 0
                var count = 0
                for y in 0..<a.pixelsHigh {
                    for i in 0..<a.bytesPerRow {
                        let x = i / bpp
                        if y >= spider.y0 && y < spider.y1 && x >= spider.x0 && x < spider.x1 { continue }
                        let by = x < sidebarEdge ? y + dy : y
                        guard by >= 0 && by < b.pixelsHigh else { continue }
                        if pa[y * a.bytesPerRow + i] != pb[by * b.bytesPerRow + i] { count += 1 }
                    }
                }
                return count
            }
            var differing = countDiffering(sidebarShift: 0)
            if differing != 0 && name.contains("-settings-") {
                // Settings' sidebar sometimes lands 1 px higher or lower right after a theme switch, in
                // either tree (layout timing). Aligned by that pixel, every pixel must match.
                for dy in [-1, 1] where countDiffering(sidebarShift: dy) == 0 {
                    print("NOTE \(name): the Settings sidebar was drawn \(dy > 0 ? "1 px higher" : "1 px lower") than 237403a's; aligned, every pixel matches")
                    differing = 0
                }
            }
            return differing
        }
        /// Differing bytes between this run's picture and 237403a's (nil: nothing to compare).
        func compareWithBefore(_ name: String) -> Int? {
            guard let before = beforeFolder, !name.hasPrefix("midnight-") else { return nil }
            return compare(shots.appendingPathComponent(name + ".png"), URL(fileURLWithPath: before).appendingPathComponent(name + ".png"), name)
        }
        /// Layout sometimes lands a sub-view 1 px off for a moment (in either tree). A Parchment or Light
        /// picture that differs from 237403a's is drawn again, up to 3 times in all; only a byte-identical
        /// take passes, and every retake is logged.
        func retake(_ name: String, after attempt: Int) -> Bool {
            guard let differing = compareWithBefore(name), differing != 0, attempt < 3 else { return false }
            retakes[name] = attempt
            print("RETAKE \(name): take \(attempt) differs from 237403a in \(differing) bytes; drawing it again")
            return true
        }

        let themes: [(name: String, choice: ThemeChoice, appearance: NSAppearance.Name)] = [("midnight", .midnight, .darkAqua), ("parchment", .parchment, .aqua), ("light", .system, .aqua)]
        for theme in themes {
            let appearance = NSAppearance(named: theme.appearance)
            // Match my Mac reads AppleInterfaceStyle. The argument domain is volatile.
            var mac = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            if theme.choice == .system { mac["AppleInterfaceStyle"] = "Light" }
            else { mac.removeValue(forKey: "AppleInterfaceStyle") }
            UserDefaults.standard.setVolatileDomain(mac, forName: UserDefaults.argumentDomain)
            defaults.set(theme.choice.rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = appearance
            pump(1.0)
            /// The app applies the saved theme when a window appears (Match my Mac: the system's
            /// appearance). Re-assert the one this theme stands for, as that Mac would give it.
            /// (Longer than strictly needed: right after a theme switch, layout can land a point off for a moment.)
            func settle(_ host: NSView) { pump(0.3); NSApplication.shared.appearance = appearance; for _ in 0..<6 { host.layoutSubtreeIfNeeded(); pump(0.3) } }

            // MARK: Main window: Collaboration, Alexandria, Future, Workbench
            for state in ["room", "alexandria", "future", "workbench"] {
                var attempt = 0
                repeat { attempt += 1
                if store.conversation.id != team.id { _ = store.selectConversation(team.id) }
                AlexandriaState.initialDrawer = state == "alexandria" ? .alexandria : state == "future" ? .future : state == "workbench" ? .workbench : nil
                if state == "workbench" { presenter.openCard = "F000001"; presenter.scrollTo = nil } else { presenter.openCard = nil }
                let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications())))
                host.appearance = appearance
                host.frame = NSRect(x: 0, y: 0, width: 1440, height: 900)
                let window = MidnightShotWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = appearance
                window.backgroundColor = SilkwireTheme.windowNSColor // WindowChrome, as the app's main window
                window.contentView = host
                window.orderFront(nil) // parked off every screen by AgentTestOffscreen
                settle(host)
                guard !NSApplication.shared.isActive, window.frame.maxX < 0 || window.frame.maxY < 0 else { throw nativeFailure("Shots window must stay off screen") }
                if state == "alexandria", let library = AgentTestWorkbench.library { library.show(page: startHere) }
                fixtureAccounts()
                for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) }
                if let picture = try capture(window, "\(theme.name)-\(state)") {
                    report.append("\(picture.name)\t\(hex(dominant(picture)))\t-")
                    if theme.name == "midnight" { midnight.append(picture) }
                }
                window.orderOut(nil); window.contentView = nil; window.close()
                pump(0.2)
                } while retake("\(theme.name)-\(state)", after: attempt)
            }
            AlexandriaState.initialDrawer = nil
            presenter.openCard = nil

            // MARK: Settings: every page, a teammate page, and one with a warning and an error.
            let pages: [(String, AppSettingsSection, String?, String?)] = AppSettingsSection.allCases.map { ("settings-\($0.rawValue)", $0, nil, nil) }
                + [("settings-teammate-claude", .teammates, "claude", nil),
                   ("settings-warning", .teammates, "all", "Synthetic fixture: the library folder could not be saved (test data).")]
            for (name, section, teammate, storageError) in pages {
                var attempt = 0
                repeat { attempt += 1
                SettingsNavigation.shared.show(section, teammate: teammate ?? "all")
                fixtureAccounts()
                store.storageError = storageError
                let size = NSSize(width: 1184, height: 794)
                let host = NSHostingView(rootView: UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: size))
                host.appearance = appearance
                host.frame = NSRect(origin: .zero, size: size)
                // The Settings scene's window: a plain titled window (no WindowChrome).
                let window = MidnightShotWindow(contentRect: host.bounds, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.appearance = appearance
                window.contentView = host
                window.orderFront(nil)
                settle(host)
                guard window.frame.maxX < 0 || window.frame.maxY < 0 else { throw nativeFailure("Shots window must stay off screen") }
                fixtureAccounts(); for _ in 0..<2 { host.layoutSubtreeIfNeeded(); pump(0.3) }
                print("window \(theme.name)-\(name): appearance \(window.effectiveAppearance.name.rawValue), transparent title \(window.titlebarAppearsTransparent), id \(window.identifier?.rawValue ?? "-")")
                if let picture = try capture(window, "\(theme.name)-\(name)") {
                    // The page: right of the 236 pt sidebar, below the title bar, bottom strip of the page.
                    let page = dominant(picture, inside: (0.25, 0.86, 0.74, 0.12))
                    report.append("\(picture.name)\t\(hex(dominant(picture)))\t\(hex(page))")
                    if theme.name == "midnight" { midnight.append(picture); midnightSettings.append(picture) }
                }
                window.orderOut(nil); window.contentView = nil; window.close()
                pump(0.2)
                } while retake("\(theme.name)-\(name)", after: attempt)
            }
            store.storageError = nil

            // MARK: Onboarding (the first step)
            var attempt = 0
            repeat { attempt += 1
                let host = NSHostingView(rootView: OnboardingView(store: store, setup: SetupModel.shared))
                host.appearance = appearance
                host.frame = NSRect(x: 0, y: 0, width: 960, height: 640)
                let window = MidnightShotWindow(contentRect: host.bounds, styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.appearance = appearance
                window.contentView = host
                window.orderFront(nil)
                settle(host)
                if let picture = try capture(window, "\(theme.name)-onboarding", contentOnly: true) {
                    report.append("\(picture.name)\t\(hex(dominant(picture)))\t-")
                    if theme.name == "midnight" { midnight.append(picture) }
                }
                window.orderOut(nil); window.contentView = nil; window.close()
                pump(0.2)
            } while retake("\(theme.name)-onboarding", after: attempt)
        }
        NSApplication.shared.appearance = nil
        // One line per picture (the last take).
        report = report.enumerated().filter { item in !report[(item.offset + 1)...].contains { $0.split(separator: "\t").first == item.element.split(separator: "\t").first } }.map(\.element)
        try (report.joined(separator: "\n") + "\n").write(to: shots.appendingPathComponent("dominant.tsv"), atomically: true, encoding: .utf8)
        print(report.joined(separator: "\n"))

        // MARK: Checks on the Midnight pictures
        // Pinned as literals (not read from the app), so a wrong palette value can't pass by agreeing with itself.
        // Plus #19181f: the system's own grouped-section wash (white, about 4%) over the base #0f0e15.
        // SwiftUI on macOS draws grouped Settings sections itself; no Form-level modifier recolors them.
        let palette: [(Int, Int, Int)] = [(0x12, 0x10, 0x19), (0x13, 0x11, 0x19), (0x0f, 0x0e, 0x15), (0x19, 0x17, 0x22), (0x14, 0x12, 0x19), (0x21, 0x1e, 0x2c), (0x1d, 0x1a, 0x27), (0x0c, 0x0b, 0x11),
                                          (0x19, 0x18, 0x1f)]
        func near(_ a: (Int, Int, Int), _ b: (Int, Int, Int)) -> Bool { abs(a.0 - b.0) <= 1 && abs(a.1 - b.1) <= 1 && abs(a.2 - b.2) <= 1 }
        func inPalette(_ c: (Int, Int, Int)) -> Bool { palette.contains { near($0, c) } }
        check(midnight.count == 4 + AppSettingsSection.allCases.count + 2 + 1, "every Midnight surface was drawn (\(midnight.count) pictures)")
        for picture in midnight {
            let main = dominant(picture)
            check(!neutral(main), "\(picture.name): the largest flat area is not neutral charcoal (\(hex(main)))")
            check(inPalette(main), "\(picture.name): the largest flat area is a Midnight palette color (\(hex(main)))")
            guard !picture.name.hasSuffix("onboarding") else { continue } // a sheet: no title bar
            // The title bar strip (top 28 pt).
            let title = dominant(picture, inside: (0.2, 0, 0.6, 28 * 2 / Double(picture.height)))
            check(inPalette(title) && !neutral(title), "\(picture.name): the title bar is a Midnight palette color, not system charcoal (\(hex(title)))")
        }
        for picture in midnightSettings {
            let page = dominant(picture, inside: (0.25, 0.86, 0.74, 0.12))
            check(inPalette(page) && !neutral(page), "\(picture.name): the page behind the content is a Midnight palette color (drew \(hex(page)))")
            let side = dominant(picture, inside: (0.01, 0.7, 0.15, 0.2))
            check(near(side, (0x13, 0x11, 0x19)), "\(picture.name): the Settings sidebar is the palette's sidebar #131119 (drew \(hex(side)))")
        }
        // MARK: Parchment and Light are unchanged
        if beforeFolder != nil {
            for name in try files.contentsOfDirectory(atPath: shots.path).filter({ ($0.hasPrefix("parchment-") || $0.hasPrefix("light-")) && $0.hasSuffix(".png") }).sorted() {
                let differing = compareWithBefore(String(name.dropLast(4))) ?? -1
                let takes = retakes[String(name.dropLast(4))].map { " after \($0) retake\($0 == 1 ? "" : "s")" } ?? ""
                var proven = differing == 0
                if !proven, let before = beforeFolder {
                    // Parchment and Light draw identically. If 237403a's own two pictures of this surface
                    // disagree, its picture jittered: this one passes only if it is byte-identical to this
                    // run's other-theme picture, and that one is byte-identical to 237403a's.
                    let stem = String(name.dropLast(4)), other = stem.hasPrefix("light-") ? "parchment-" + stem.dropFirst(6) : "light-" + stem.dropFirst(10)
                    let beforeURL = URL(fileURLWithPath: before)
                    if compare(beforeURL.appendingPathComponent(stem + ".png"), beforeURL.appendingPathComponent(other + ".png"), stem) > 0,
                       compare(shots.appendingPathComponent(stem + ".png"), shots.appendingPathComponent(other + ".png"), stem) == 0,
                       compareWithBefore(other) == 0 {
                        print("NOTE \(name): 237403a's own \(stem) and \(other) differ (its picture jittered); this \(stem) is byte-identical to this run's \(other), which is byte-identical to 237403a's")
                        proven = true
                    }
                }
                check(proven, "\(name): identical to 237403a\(takes) (\(differing) differing bytes)")
            }
        }
        print("MidnightPaletteShotsTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
