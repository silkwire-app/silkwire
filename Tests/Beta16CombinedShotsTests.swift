import AppKit
import Foundation
import SwiftUI
import Vision

// Beta 14 onboarding polish (Jason's Dec 13 MacBook run): five numbered steps, one "Continue" from
// Connect, step 5 "Your project (optional)" ending in "Start chatting", detection that looks again
// when the app becomes active / on Add a teammate and Connect / before offering an install,
// "Connect <name>" once an app is found, the account links on one line, a legend drawn like the
// threads, and the folder drawn only once chosen.
//
// Drawn offscreen in the real setup window (960 x 640, the size setup always has) in Midnight,
// Parchment and Phosphor, read back with on-device OCR and pixels. Everything is synthetic: a fresh
// library in a temporary folder, fixture "apps" (plain files in the fixture's own folder that the
// scanner looks for), a fake sign-in tool and fake teammates. Nothing is installed, downloaded or
// signed in; no provider is contacted. SILKWIRE_ONBOARDING_FIVE_SHOTS=<folder> keeps the PNGs.

@MainActor fileprivate func offscreenRect(width: CGFloat, height: CGFloat) -> NSRect {
    let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    let union = screens.isNull ? NSRect(x: 0, y: 0, width: 10000, height: 10000) : screens
    return NSRect(x: union.minX - 14000, y: union.minY - 14000, width: width, height: height)
}

/// The fixture Mac: which apps are present (files) and which accounts are signed in.
@MainActor fileprivate enum Fixture {
    static var folder = URL(fileURLWithPath: "/nonexistent")
    static func app(_ provider: String) -> URL { folder.appendingPathComponent("Apps/\(provider)-fixture") }
    static func present(_ provider: String) -> Bool { FileManager.default.fileExists(atPath: app(provider).path) }
    static func add(_ provider: String) {
        try? FileManager.default.createDirectory(at: app(provider).deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: app(provider).path, contents: Data("fixture\n".utf8))
    }
    static func remove(_ provider: String) { try? FileManager.default.removeItem(at: app(provider)) }
    static var signedIn: Set<String> = ["codex"]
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
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { Fixture.sent += 1 }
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
    var starts: [String] = []
    func start(_ provider: String, progress: @escaping (String) -> Void, ended: @escaping (SetupSignInEnd) -> Void) -> (started: Bool, reason: String) {
        self.provider = provider; starts.append(provider)
        progress("Finish signing in in the browser window that opened.")
        return (true, "")
    }
    func cancel() { provider = nil }
}

fileprivate struct Word { let text: String; let rect: CGRect }
fileprivate struct Shot {
    let words: [Word]
    let pixels: [UInt8]
    let width: Int, height: Int, scale: CGFloat
    var text: String { words.map(\.text).joined(separator: " ") }
    /// Letters and digits only, lowercased: OCR line breaks and punctuation don't matter.
    func reads(_ phrase: String) -> Bool {
        func plain(_ s: String) -> String { String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
        return plain(text).contains(plain(phrase))
    }
    func word(_ part: String) -> Word? { words.first { $0.text.localizedCaseInsensitiveContains(part) } }
    /// RGB at a point (points from the top left).
    func rgb(_ x: CGFloat, _ y: CGFloat) -> (Int, Int, Int)? {
        let px = Int(x * scale), py = Int(y * scale)
        guard px >= 0, py >= 0, px < width, py < height else { return nil }
        let i = (py * width + px) * 4
        return (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
    }
    /// The x (points) of every pixel in a rectangle within `tolerance` of a colour.
    func xs(_ color: (Int, Int, Int), in rect: CGRect, tolerance: Int = 36) -> [CGFloat] {
        var out: [CGFloat] = []
        var y = rect.minY
        while y < rect.maxY {
            var x = rect.minX
            while x < rect.maxX {
                if let c = rgb(x, y), abs(c.0 - color.0) <= tolerance, abs(c.1 - color.1) <= tolerance, abs(c.2 - color.2) <= tolerance { out.append(x) }
                x += 1 / scale
            }
            y += 1 / scale
        }
        return out
    }
    /// How many pixels in a rectangle (points) are within `tolerance` of a colour.
    func count(_ color: (Int, Int, Int), in rect: CGRect, tolerance: Int = 36) -> Int {
        var n = 0
        var y = rect.minY
        while y < rect.maxY {
            var x = rect.minX
            while x < rect.maxX {
                if let c = rgb(x, y), abs(c.0 - color.0) <= tolerance, abs(c.1 - color.1) <= tolerance, abs(c.2 - color.2) <= tolerance { n += 1 }
                x += 1 / scale
            }
            y += 1 / scale
        }
        return n
    }
}


// Beta 16 combined, brief test 4 (scratch harness, never committed). Midnight and Parchment,
// every window 900 pt tall: (1) the empty sidebar in a fresh library, (2) setup's Step 5,
// (3) the sidebar with the new Usage line beside an open room. Fixture teammates, disposable
// libraries; nothing leaves the machine.
private final class B16ShotsWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct Beta16CombinedShotsTests {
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
        guard let out = ProcessInfo.processInfo.environment["SILKWIRE_BETA16_COMBINED_SHOTS"] else { throw nativeFailure("Set SILKWIRE_BETA16_COMBINED_SHOTS") }
        let shots = URL(fileURLWithPath: out, isDirectory: true)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        let height: CGFloat = 900
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("beta16-shots-" + UUID().uuidString)
        defer { try? files.removeItem(at: base) }
        let fresh = base.appendingPathComponent("Fresh"), used = base.appendingPathComponent("Used")
        for folder in [fresh, used] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        Fixture.folder = base.appendingPathComponent("Fixture")
        Fixture.signedIn = ["codex"]
        func useLibrary(_ library: URL) {
            SetupModel.folderOverride = library.appendingPathComponent("Setup", isDirectory: true)
            AgentBriefing.folderOverride = library.appendingPathComponent("About You", isDirectory: true)
            UserIdentity.invalidate()
        }
        let savedTheme = SilkwireDefaults.store.object(forKey: ThemeChoice.storageKey)
        defer { SilkwireDefaults.store.set(savedTheme, forKey: ThemeChoice.storageKey) }
        func setTheme(_ theme: ThemeChoice, _ window: NSWindow) {
            SilkwireDefaults.store.set(theme.rawValue, forKey: ThemeChoice.storageKey)
            AppearanceFollow.shared.applySaved()
            window.appearance = NSAppearance(named: theme == .parchment ? .aqua : .darkAqua); NSApp.appearance = window.appearance
            // As the app's own window: transparent title bar over the theme's window colour.
            window.titlebarAppearsTransparent = true
            window.backgroundColor = SilkwireTheme.windowNSColor
            spin(5)
        }
        func capture(_ name: String, _ view: NSView) -> Shot {
            view.layoutSubtreeIfNeeded(); view.display()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return Shot(words: [], pixels: [], width: 0, height: 0, scale: 1) }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let image = rep.cgImage else { return Shot(words: [], pixels: [], width: 0, height: 0, scale: 1) }
            if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? png.write(to: shots.appendingPathComponent(name + ".png")) }
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            let size = view.bounds.size
            let words = (request.results ?? []).compactMap { observation -> Word? in
                guard let text = observation.topCandidates(1).first?.string else { return nil }
                let box = observation.boundingBox
                return Word(text: text, rect: CGRect(x: box.minX * size.width, y: (1 - box.maxY) * size.height, width: box.width * size.width, height: box.height * size.height))
            }
            print("SHOT \(name).png \(image.width)x\(image.height) px for \(Int(size.width))x\(Int(size.height)) pt; read: \(words.map(\.text).joined(separator: " | ").prefix(700))")
            return Shot(words: words, pixels: [], width: image.width, height: image.height, scale: CGFloat(image.width) / size.width)
        }
        func workspaceWindow(_ store: ConversationStore, _ name: String, width: CGFloat, themes: [ThemeChoice] = [.midnight, .parchment]) -> [ThemeChoice: Shot] {
            let host = NSHostingView(rootView: AnyView(EmptyView()))
            host.frame = CGRect(x: 0, y: 0, width: width, height: height)
            let window = B16ShotsWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            var out: [ThemeChoice: Shot] = [:]
            for theme in themes {
                setTheme(theme, window)
                host.appearance = window.appearance
                host.rootView = AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, theme == .parchment ? .light : .dark))
                spin(8)
                out[theme] = capture("\(name)-\(theme.rawValue)", host)
            }
            check(window.frame.maxX < 0 && window.frame.maxY < 0 && !NSApp.isActive, "\(name): the window stayed offscreen")
            return out
        }

        // MARK: 1. Fresh library: the empty sidebar
        useLibrary(fresh)
        let freshEnv = WorkspaceEnvironment(staging: true, library: fresh)
        let store = ConversationStore(directory: fresh, transportFactory: { agent, _ in FixtureTransport(agent) }, environment: freshEnv, workspaceSandbox: freshEnv)
        check(store.storageError == nil, "the fresh disposable library opens")
        check(store.sidebarTeam(store.activeProject!).isEmpty && store.conversations.allSatisfy(store.isBootstrapRoom), "fresh library: no teammates, only the hidden starter record")
        let empty = workspaceWindow(store, "03-empty-sidebar-fresh-library", width: 1120)
        for (theme, shot) in empty {
            check((shot.reads("Your rooms start here") || shot.reads("Add a teammate and start chatting")) && !shot.reads("Get started"), "\(theme.title) fresh library: the empty-room message, no 'Get started'")
            check(shot.reads("your teammates.") && !shot.text.contains("Claude") && !shot.text.contains("Codex"), "\(theme.title) fresh library: the Usage line shows; no teammate rows")
        }

        // MARK: 2. Setup's Step 5
        Fixture.add("codex")
        OnboardingView.testConnector = { FixtureSignIn() }
        OnboardingView.testInstalled = { Fixture.present($0) }
        defer { OnboardingView.testConnector = nil; OnboardingView.testInstalled = nil; OnboardingView.testDriver = nil; SetupModel.folderOverride = nil; AgentBriefing.folderOverride = nil }
        let driver = OnboardingTestDriver(); OnboardingView.testDriver = driver
        // In the app, setup is a 960x640 sheet over the main window. An offscreen picture can't hold a
        // real sheet, so the app's own setup view is drawn where the sheet sits: top centre, over the
        // fresh library's 1120x900 window.
        // Two hosting views in one container, so setup keeps its own state, as a real sheet does.
        let setupView = NSView(frame: NSRect(x: 0, y: 0, width: 1120, height: height))
        let behind = NSHostingView(rootView: ConversationView(store: store, notifications: CompletionNotifications()))
        behind.frame = setupView.bounds; behind.autoresizingMask = [.width, .height]
        let dim = NSView(frame: setupView.bounds); dim.wantsLayer = true; dim.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.25).cgColor
        let sheet = NSHostingView(rootView: OnboardingView(store: store, setup: SetupModel()))
        sheet.frame = NSRect(x: (1120 - 960) / 2, y: height - 640, width: 960, height: 640)
        sheet.wantsLayer = true; sheet.shadow = { let s = NSShadow(); s.shadowBlurRadius = 24; s.shadowColor = NSColor.black.withAlphaComponent(0.45); return s }()
        for view in [behind, dim, sheet] { setupView.addSubview(view) }
        let setupWindow = B16ShotsWindow(contentRect: setupView.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        setupWindow.isReleasedWhenClosed = false
        setupWindow.contentView = setupView
        setupWindow.orderFront(nil)
        defer { setupWindow.orderOut(nil); setupWindow.contentView = nil; setupWindow.close() }
        spin(6)
        func reading() -> OnboardingTestDriver.Reading { driver.read!() }
        check(wait { driver.read != nil } && reading().eyebrow == "STEP 1 OF 5 · WELCOME", "setup opens at step 1")
        driver.primary!(); spin(8)
        driver.setName!("Robin"); driver.primary!(); spin(8)
        check(reading().step == .team && wait { reading().states[.chatGPT]?.isFound == true }, "step 3: the fixture ChatGPT app is found")
        if !reading().picks.contains(.chatGPT) { driver.toggle!(.chatGPT); spin() }
        driver.primary!(); spin(8)
        check(reading().step == .connect, "step 4 (\(reading().eyebrow))")
        driver.setUp!(.chatGPT)
        check(wait(20) { reading().states[.chatGPT]?.isReady == true && !store.connectionsLoading }, "ChatGPT connects (fixture account)")
        spin(4)
        driver.primary!(); spin(8)
        check(reading().step == .project && reading().eyebrow == "STEP 5 OF 5 · YOUR PROJECT (OPTIONAL)" && reading().primaryTitle == "Start chatting",
              "step 5 of 5 · Your project (optional), 'Start chatting' (\(reading().eyebrow) / \(reading().primaryTitle))")
        for theme in [ThemeChoice.midnight, .parchment] {
            setTheme(theme, setupWindow)
            let shot = capture("02-step5-\(theme.rawValue)", setupView)
            check(reading().step == .project && shot.reads("Start chatting") && shot.reads("Set up a project") && shot.height == Int(height * shot.scale), "\(theme.title) step 5 on screen in the 900-pt window")
            check(shot.reads("Your teammates won't have access until you grant it"), "\(theme.title) step 5 shows Part A's corrected folder wording")
        }
        check(Fixture.sent == 0, "nothing was sent during setup")
        setupWindow.orderOut(nil)

        // MARK: 3. Sidebar with the Usage line, beside an open room
        useLibrary(used)
        try SetupModel.persist(SetupState(completed: true)); SetupModel.shared.reload()
        try SetupModel.shared.setName("Jason", share: false)
        try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder)
        var project = Project(); project.name = "Silkwire"; project.participants = ["claude", "codex"]; project.autoPlaceholder = false; project.expanded = true
        func room(_ title: String, agent: String? = nil, age: Double, lines: [(String, String)]) -> Conversation {
            var room = Conversation(); room.title = title; room.projectID = project.id
            room.focusedAgent = agent; room.recipient = agent ?? "team"; room.roomMembers = agent.map { [$0] } ?? project.participants
            room.messages = lines.enumerated().map { i, line in Message(author: line.0, text: line.1, state: line.0 == "Jason" ? "sent" : "completed", createdAt: Date(timeIntervalSinceNow: -age - Double(60 * (lines.count - i)))) }
            room.updatedAt = Date(timeIntervalSinceNow: -age)
            return room
        }
        let breakroom = room("Beta 16 review", age: 60, lines: [("Jason", "Beta 16 is assembled. What should we check first?"),
                                                                ("Claude", "Start with the first-run flow: a fresh library, then Step 5."),
                                                                ("Codex", "Then a pictures-only message to a teammate who can't take the pictures.")])
        let planning = room("Planning", age: 600, lines: [("Jason", "Notes for Planning."), ("Claude", "Got it.")])
        let codexRoom = room("Codex · one on one", agent: "codex", age: 1200, lines: [("Jason", "One-on-one notes."), ("Codex", "Got it.")])
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.backgroundRoom = true; preferences.completionChime = false; preferences.grok.created = false
        var workspace = ConversationWorkspace(activeID: breakroom.id, conversations: [breakroom, planning, codexRoom], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: used.appendingPathComponent("workspace.json"))
        let usedEnv = WorkspaceEnvironment(staging: true, library: used)
        let usedStore = ConversationStore(directory: used, transportFactory: { agent, _ in FixtureTransport(agent) }, environment: usedEnv, workspaceSandbox: usedEnv, sqlite: false)
        defer { usedStore.shutdown() }
        check(usedStore.storageError == nil && usedStore.conversation.id == breakroom.id, "the disposable used library opens with 'Beta 16 review' open")
        let usage = workspaceWindow(usedStore, "01-sidebar-usage-open-room", width: 1100)
        for (theme, shot) in usage {
            check(shot.reads("your teammates.") && !shot.reads("isn't fully reliable"), "\(theme.title): the sidebar's Usage line reads 'Usage appears here when you connect your teammates.'")
            check(shot.reads("Beta 16 is assembled") && shot.reads("Beta 16 review"), "\(theme.title): the open room and its messages are on screen")
        }
        print("Beta16CombinedShotsTests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
