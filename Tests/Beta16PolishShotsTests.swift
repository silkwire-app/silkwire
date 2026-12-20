import AppKit
import Foundation
import SwiftUI
import Vision

// Beta 16 polish: pictures of every app change, in Midnight, Parchment and Phosphor, drawn from the
// app's own views offscreen and read back with on-device OCR. Disposable libraries, fixture
// teammates and a fixture Mac; nothing is installed, signed in or sent anywhere.
// SILKWIRE_BETA16_POLISH_SHOTS=<folder> is required: the pictures are the point.
//
//  1  setup: the welcome card (fits the fixed 960 × 640 setup window with no scrolling)
//  11 setup: step 3 (Add a teammate) and step 4 (Connect): the line under the web names who is
//     "chosen" until they connect; the OpenClaw line's room above the footer divider
//  4, 5, 7, 10  a room: "Replying…" while a reply streams, your own words brighter than the
//     teammates', paragraph and bullet spacing, and the narrowest sidebar (Ari and PROJECTS)
//  3, 9 Settings › General: the renamed setting, on in a new library; the footer's version
//  8  Ari, large, as each theme draws her (Phosphor's own finish)

@MainActor fileprivate func offscreenRect(width: CGFloat, height: CGFloat) -> NSRect {
    let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    let union = screens.isNull ? NSRect(x: 0, y: 0, width: 10000, height: 10000) : screens
    return NSRect(x: union.minX - 14000, y: union.minY - 14000, width: width, height: height)
}

@MainActor fileprivate enum Fixture {
    static var folder = URL(fileURLWithPath: "/nonexistent")
    static func app(_ provider: String) -> URL { folder.appendingPathComponent("Apps/\(provider)-fixture") }
    static func present(_ provider: String) -> Bool { FileManager.default.fileExists(atPath: app(provider).path) }
    static func add(_ provider: String) {
        try? FileManager.default.createDirectory(at: app(provider).deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: app(provider).path, contents: Data("fixture\n".utf8))
    }
    static var signedIn: Set<String> = ["codex"]
    /// Replies stream this and never finish, so a room stays "Replying…" for its picture.
    static var streaming = "Looking at the build now. First"
    static var sent = 0
}

@MainActor fileprivate final class FixtureTransport: NativeAgentTransport {
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        guard Fixture.signedIn.contains(agent) else { throw nativeFailure("Not signed in on this fixture Mac.") }
        let value = saved ?? ProviderIdentity(id: "fixture-\(agent)-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Fixture.sent += 1
        let handler = eventHandler
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { handler?(.delta(Fixture.streaming)) }
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail {
        let status: ConnectorStatus = Fixture.signedIn.contains(agent) ? .confirmed : .signedOut
        return ConnectionDetail(agent: agent, installed: Fixture.present(agent), signedIn: status == .confirmed, account: status == .confirmed ? "fixture account" : "Not signed in",
                                model: "Provider default", effort: "Provider default", speed: "Provider default", permissions: "Not checked", usage: [], models: [], note: nil, accountStatus: status)
    }
}

@MainActor fileprivate final class FixtureSignIn: SetupSignInConnector {
    var provider: String?
    func start(_ provider: String, progress: @escaping (String) -> Void, ended: @escaping (SetupSignInEnd) -> Void) -> (started: Bool, reason: String) {
        self.provider = provider
        progress("Finish signing in in the browser window that opened.")
        return (true, "")
    }
    func cancel() { provider = nil }
}

fileprivate struct Word { let text: String; let rect: CGRect }
fileprivate struct Shot {
    let words: [Word]
    let size: CGSize
    var text: String { words.map(\.text).joined(separator: " ") }
    func reads(_ phrase: String) -> Bool {
        func plain(_ s: String) -> String { String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
        return plain(text).contains(plain(phrase))
    }
    func word(_ part: String) -> Word? { words.first { $0.text.localizedCaseInsensitiveContains(part) } }
}

private final class PolishShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct Beta16PolishShotsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) } }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApp.setActivationPolicy(.prohibited)
        func spin(_ n: Int = 3) { for _ in 0..<n { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) } }
        func wait(_ seconds: Double = 15, _ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline { if condition() { return true }; RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            return condition()
        }
        let files = FileManager.default
        guard let out = ProcessInfo.processInfo.environment["SILKWIRE_BETA16_POLISH_SHOTS"] else { print("Set SILKWIRE_BETA16_POLISH_SHOTS to a folder for the pictures."); exit(2) }
        let shots = URL(fileURLWithPath: out, isDirectory: true)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("beta16-polish-shots-" + UUID().uuidString)
        defer { try? files.removeItem(at: base) }
        let fresh = base.appendingPathComponent("Fresh"), used = base.appendingPathComponent("Used")
        for folder in [fresh, used] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        Fixture.folder = base.appendingPathComponent("Fixture")
        func useLibrary(_ library: URL) {
            SetupModel.folderOverride = library.appendingPathComponent("Setup", isDirectory: true)
            AgentBriefing.folderOverride = library.appendingPathComponent("About You", isDirectory: true)
            UserIdentity.invalidate()
        }
        let themes: [ThemeChoice] = [.midnight, .parchment, .phosphor]
        let savedTheme = SilkwireDefaults.store.object(forKey: ThemeChoice.storageKey)
        defer { SilkwireDefaults.store.set(savedTheme, forKey: ThemeChoice.storageKey) }
        func setTheme(_ theme: ThemeChoice, _ window: NSWindow) {
            SilkwireDefaults.store.set(theme.rawValue, forKey: ThemeChoice.storageKey)
            AppearanceFollow.shared.applySaved()
            window.appearance = NSAppearance(named: theme == .parchment ? .aqua : .darkAqua); NSApp.appearance = window.appearance
            window.titlebarAppearsTransparent = true
            window.backgroundColor = SilkwireTheme.windowNSColor
            spin(5)
        }
        var taken: [String] = []
        func capture(_ name: String, _ view: NSView, crop: CGRect? = nil) -> Shot {
            view.layoutSubtreeIfNeeded(); view.display()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return Shot(words: [], size: .zero) }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard var image = rep.cgImage else { return Shot(words: [], size: .zero) }
            var size = view.bounds.size
            if let crop {
                let scale = CGFloat(image.width) / view.bounds.width
                if let part = image.cropping(to: CGRect(x: crop.minX * scale, y: crop.minY * scale, width: crop.width * scale, height: crop.height * scale)) { image = part; size = crop.size }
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
            print("SHOT \(name).png \(image.width)x\(image.height) px for \(Int(size.width))x\(Int(size.height)) pt; read: \(words.map(\.text).joined(separator: " | ").prefix(600))")
            return Shot(words: words, size: size)
        }
        func host<V: View>(_ view: V, size: CGSize, theme: ThemeChoice) -> (NSWindow, NSHostingView<AnyView>) {
            let hosting = NSHostingView(rootView: AnyView(view.environment(\.colorScheme, theme == .parchment ? .light : .dark)))
            hosting.frame = CGRect(origin: .zero, size: size)
            let window = PolishShotWindow(contentRect: hosting.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderFront(nil)
            setTheme(theme, window)
            hosting.appearance = window.appearance
            spin(8)
            return (window, hosting)
        }
        func close(_ window: NSWindow) {
            check(window.frame.maxX < 0 && window.frame.maxY < 0 && !NSApp.isActive, "the picture window stayed offscreen")
            window.orderOut(nil); window.contentView = nil; window.close(); spin(2)
        }

        // MARK: 1 and 11. Setup, in a fresh library
        useLibrary(fresh)
        let freshEnv = WorkspaceEnvironment(staging: true, library: fresh)
        let store = ConversationStore(directory: fresh, transportFactory: { agent, _ in FixtureTransport(agent) }, environment: freshEnv, workspaceSandbox: freshEnv)
        check(store.storageError == nil, "the fresh disposable library opens")
        check(store.preferences.backgroundRoom && store.livePanes, "item 3: a new library starts with multiple rooms on")
        Fixture.add("codex")
        Fixture.signedIn = ["codex"]
        OnboardingView.testConnector = { FixtureSignIn() }
        OnboardingView.testInstalled = { Fixture.present($0) }
        defer { OnboardingView.testConnector = nil; OnboardingView.testInstalled = nil; OnboardingView.testDriver = nil; SetupModel.folderOverride = nil; AgentBriefing.folderOverride = nil }
        let driver = OnboardingTestDriver(); OnboardingView.testDriver = driver
        let setupSize = CGSize(width: 960, height: 640)
        let setupHost = NSHostingView(rootView: OnboardingView(store: store, setup: SetupModel()))
        setupHost.frame = CGRect(origin: .zero, size: setupSize)
        let setupWindow = PolishShotWindow(contentRect: offscreenRect(width: 960, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        setupWindow.isReleasedWhenClosed = false
        setupWindow.contentView = setupHost
        setupWindow.orderFront(nil)
        spin(6)
        func reading() -> OnboardingTestDriver.Reading { driver.read!() }
        /// The setup content's scroll view: its content's height against what shows.
        func scrollFit() -> (content: CGFloat, visible: CGFloat)? {
            func find(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView, scroll.frame.width > 400, scroll.frame.width < 700 { return scroll }
                for sub in view.subviews { if let found = find(sub) { return found } }
                return nil
            }
            guard let scroll = find(setupHost), let document = scroll.documentView else { return nil }
            return (document.frame.height, scroll.contentView.bounds.height)
        }
        let footerTop: CGFloat = 640 - 76 - 1
        check(wait { driver.read != nil } && reading().step == .welcome, "setup opens on the welcome card")
        for theme in themes {
            setTheme(theme, setupWindow); setupHost.appearance = setupWindow.appearance; spin(4)
            let shot = capture("01-welcome-\(theme.rawValue)", setupHost)
            for line in ["You and your agents.", "One room. Or many.", "Bring your super intelligent agents together from different apps.", "Talk one on one, or let them collaborate.",
                         "ChatGPT, Claude, Grok, and more.", "Work in multiple rooms at once.", "Plan a product launch with one agent while three others build your website in another room.",
                         "Sign in with accounts you already have", "A few minutes to set up", "Created by Jason Armstrong", "Open source"] {
                check(shot.reads(line), "\(theme.title) welcome reads “\(line)”")
            }
            if let fit = scrollFit() {
                check(fit.content <= fit.visible + 0.5, "\(theme.title) welcome fits with no scrolling: content \(Int(fit.content)) pt in \(Int(fit.visible)) pt")
            } else { check(false, "\(theme.title) welcome: the setup scroll view was found") }
            if let footer = shot.word("Created by") {
                check(footer.rect.maxY < footerTop - 8, "\(theme.title) welcome: the last line sits above the footer divider (\(Int(footer.rect.maxY)) < \(Int(footerTop)))")
            }
            check(shot.word("Your teammates") == nil || !shot.reads("Your teammates. One room"), "\(theme.title) welcome: the old title is gone")
        }
        driver.primary!(); spin(8)
        driver.setName!("Robin"); driver.primary!(); spin(8)
        check(reading().step == .team && wait { reading().states[.chatGPT]?.isFound == true }, "step 3: the fixture ChatGPT app is found")
        if !reading().picks.contains(.chatGPT) { driver.toggle!(.chatGPT); spin() }
        if !reading().picks.contains(.claude) { driver.toggle!(.claude); spin() }
        spin(4)
        check(reading().caption == "You, with Claude and ChatGPT chosen. You can add more teammates later.", "item 11, step 3: the line under the web names who is chosen (\(reading().caption))")
        for theme in themes {
            setTheme(theme, setupWindow); setupHost.appearance = setupWindow.appearance; spin(4)
            let shot = capture("11-step3-\(theme.rawValue)", setupHost)
            check(shot.reads("Claude and ChatGPT chosen"), "\(theme.title) step 3 shows “… chosen” under the web")
            if let note = shot.word("OpenClaw agents") {
                let gap = footerTop - note.rect.maxY
                print("MEASURE \(theme.title) step 3: OpenClaw line bottom \(String(format: "%.1f", note.rect.maxY)) pt, footer divider \(Int(footerTop)) pt, gap \(String(format: "%.1f", gap)) pt; scroll \(scrollFit().map { "\(Int($0.content))/\(Int($0.visible))" } ?? "?")")
                check(gap >= 14, "\(theme.title) step 3: the OpenClaw line has room above the footer divider (gap \(String(format: "%.1f", gap)) pt)")
                if let fit = scrollFit() { check(fit.content <= fit.visible + 0.5, "\(theme.title) step 3 fits with no scrolling: content \(Int(fit.content)) pt in \(Int(fit.visible)) pt") }
            } else { check(false, "\(theme.title) step 3: the OpenClaw line is on screen") }
        }
        driver.primary!(); spin(8)
        check(reading().step == .connect, "step 4: Connect")
        driver.setUp!(.chatGPT)
        check(wait(20) { reading().states[.chatGPT]?.isReady == true && !store.connectionsLoading }, "ChatGPT connects (fixture account)")
        spin(4)
        check(reading().caption == "You and ChatGPT, with Claude chosen. You can add more teammates later.", "item 11, step 4: a connected teammate joins you; the other is still chosen (\(reading().caption))")
        for theme in themes {
            setTheme(theme, setupWindow); setupHost.appearance = setupWindow.appearance; spin(4)
            let shot = capture("11-step4-connected-\(theme.rawValue)", setupHost)
            check(shot.reads("with Claude chosen"), "\(theme.title) step 4 shows ChatGPT joined and Claude still chosen")
        }
        setupWindow.orderOut(nil); setupWindow.contentView = nil; setupWindow.close(); spin(2)
        check(Fixture.sent == 0, "nothing was sent during setup")

        // MARK: 3 and 9. Settings › General
        SettingsNavigation.shared.show(.general, teammate: "all")
        UnifiedSettingsView.bundleInfoForScreenshots = ["CFBundleShortVersionString": "2026.12.17", "CFBundleVersion": "16"]
        defer { UnifiedSettingsView.bundleInfoForScreenshots = nil }
        for theme in themes {
            let size = CGSize(width: 1184, height: 1500)
            let (window, view) = host(UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: size), size: size, theme: theme)
            let shot = capture("03-09-settings-general-\(theme.rawValue)", view)
            check(shot.reads("Allow multiple rooms to work simultaneously") && !shot.reads("Two rooms side by side"), "\(theme.title) Settings: the setting's new name")
            check(shot.reads("Version 2026.12.17 (16)"), "\(theme.title) Settings footer: the app's own version and build number")
            close(window)
        }

        // MARK: 4, 5, 7, 10. A room, in a used library
        useLibrary(used)
        try SetupModel.persist(SetupState(completed: true)); SetupModel.shared.reload()
        try SetupModel.shared.setName("Jason", share: false)
        try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder)
        var project = Project(); project.name = "Silkwire"; project.participants = ["claude", "codex"]; project.autoPlaceholder = false; project.expanded = true
        var team = Conversation(); team.title = "Beta 16 polish"; team.projectID = project.id; team.recipient = "team"; team.roomMembers = project.participants
        let start = Date(timeIntervalSinceNow: -3600)
        team.messages = [
            Message(author: "Jason", text: "What's left before the Beta 16 build?", state: "sent", createdAt: start),
            Message(author: "Claude", text: "Three things, then it's ready.\n\nFirst, the welcome card has Jason's new words, and it fits the setup window in every theme.\n\nSecond, a few small fixes:\n\n- typing goes to the room you clicked\n- the header says Replying… while replies stream\n- your own messages read a little brighter\n\nLast, a full sweep against the combined receipt.", state: "completed", createdAt: start.addingTimeInterval(60)),
            Message(author: "Codex", text: "Agreed. I'll review the sweep when it lands.", state: "completed", createdAt: start.addingTimeInterval(120)),
        ]
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.completionChime = false; preferences.grok.created = false
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: used.appendingPathComponent("workspace.json"))
        let usedEnv = WorkspaceEnvironment(staging: true, library: used)
        Fixture.signedIn = ["claude", "codex"]
        let room = ConversationStore(directory: used, transportFactory: { agent, _ in FixtureTransport(agent) }, environment: usedEnv, workspaceSandbox: usedEnv, sqlite: false)
        defer { room.shutdown() }
        check(room.storageError == nil, "the disposable used library opens")
        room.connect()
        check(wait(20) { !room.connecting && room.seats["claude"]?.state == "connected" && room.seats["codex"]?.state == "connected" }, "the fixture teammates connect")
        room.setDraft("Please start the sweep.", for: team.id)
        room.send()
        check(wait(20) { room.conversation.messages.contains { $0.state == "streaming" && $0.text.contains("Looking at the build") } }, "a reply is streaming (fixture)")
        check(room.conversation.rounds?.talking == true, "the round is in progress")
        let defaults = SilkwireDefaults.store
        let deckKey = "silo.deck.v1"
        let savedDeck = defaults.object(forKey: deckKey)
        defer { defaults.set(savedDeck, forKey: deckKey) }
        defaults.removeObject(forKey: deckKey)
        for theme in themes {
            // The height this room was really drawn at before the sidebar-names fix: its empty Usage line
            // held the window's content at 906 pt, and an 820 pt window cut off the top and bottom.
            let size = CGSize(width: 1180, height: 906)
            let (window, view) = host(ConversationView(store: room, notifications: CompletionNotifications()), size: size, theme: theme)
            spin(6)
            let shot = capture("04-05-07-room-\(theme.rawValue)", view)
            check(shot.reads("Replying") && !shot.reads("0 replies"), "item 4, \(theme.title): the header says Replying… while the reply streams, never “0 replies”")
            check(shot.reads("typing goes to the room you clicked") && shot.reads("full sweep against the combined receipt"), "\(theme.title): the reply's paragraphs and bullets are drawn")
            let side = capture("10-sidebar-narrow-\(theme.rawValue)", view, crop: CGRect(x: 0, y: 0, width: 300, height: 420))
            if let projects = side.word("PROJECTS") {
                print("MEASURE \(theme.title) narrow sidebar: PROJECTS at x \(String(format: "%.1f", projects.rect.minX)) y \(String(format: "%.1f", projects.rect.minY))")
            }
            check(side.reads("PROJECTS"), "\(theme.title) narrow sidebar: PROJECTS is drawn")
            // Item 5: open Jason's folded message (as a click on it does) so his own text is drawn.
            for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) }
            func find(_ node: NSObject, depth: Int = 0) -> NSObject? {
                guard depth < 80 else { return nil }
                if node.responds(to: NSSelectorFromString("accessibilityLabel")), let label = node.value(forKey: "accessibilityLabel") as? String, label.hasPrefix("Your message: Please start the sweep") { return node }
                let kids = node.responds(to: NSSelectorFromString("accessibilityChildren")) ? (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : []
                for kid in kids { if let hit = find(kid, depth: depth + 1) { return hit } }
                return nil
            }
            let press = NSSelectorFromString("accessibilityPerformPress")
            if let folded = find(view), folded.responds(to: press) {
                _ = folded.perform(press)
                spin(2)
                let open = capture("05-your-message-\(theme.rawValue)", view)
                check(open.reads("Please start the sweep"), "item 5, \(theme.title): your opened message is drawn in its brighter ink")
            } else { check(false, "item 5, \(theme.title): your folded message was found to open") }
            close(window)
        }

        // MARK: 8. Ari, large, as each theme draws her
        for theme in themes {
            let palette = theme.palette(systemIsDark: true)
            let ari = ZStack(alignment: .top) {
                Rectangle().fill(palette.sidebar.color)
                AriOnDivider(lineY: 150, reduceMotion: true, ariWidth: 260)
                Rectangle().fill(SilkwireTheme.line).frame(height: 1).offset(y: 150)
            }.frame(width: 420, height: 230)
            let (window, view) = host(ari, size: CGSize(width: 420, height: 230), theme: theme)
            _ = capture("08-ari-\(theme.rawValue)", view)
            close(window)
        }
        check(AriWalkModel.sidebarFinish(isDark: true, phosphor: true) == .phosphor && AriWalkModel.sidebarFinish(isDark: true) == .midnight && AriWalkModel.sidebarFinish(isDark: false) == .graphite,
              "item 8: Phosphor draws its own Ari; Midnight and Parchment keep theirs")

        try (taken.joined(separator: "\n") + "\n").write(to: shots.appendingPathComponent("pictures.txt"), atomically: true, encoding: .utf8)
        print("Beta16PolishShotsTests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
