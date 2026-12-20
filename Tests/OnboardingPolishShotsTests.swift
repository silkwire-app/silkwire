import AppKit
import Foundation
import SwiftUI
import Vision

// Onboarding polish, pass 1: Jason's exact clean-VM path, in the real setup window and the
// real first room, drawn offscreen (run with --offscreen) in light and dark, and read back
// with on-device OCR.
//
//   pick Claude and Codex → install and sign in Claude → start Codex sign-in, then cancel
//   it → Continue. Expected: "Continue" is offered; Claude replies in the first
//   room; the greeting addresses Claude; ChatGPT is found but not added.
//
// Everything is synthetic: a fresh library in a temporary folder, a fake sign-in tool, fake
// teammates, and a stand-in installer script that only writes a stub `claude` into the
// fixture's own home folder. Nothing is downloaded and no provider is contacted. Controls are
// pressed through OnboardingTestDriver, which runs exactly what each control's action runs.
// SILKWIRE_ONBOARDING_SHOTS=<folder> keeps the PNGs; otherwise they go to a temporary folder.

@MainActor fileprivate func offscreenRect(width: CGFloat, height: CGFloat) -> NSRect {
    let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    let union = screens.isNull ? NSRect(x: 0, y: 0, width: 10000, height: 10000) : screens
    return NSRect(x: union.minX - 14000, y: union.minY - 14000, width: width, height: height)
}

/// What the synthetic Mac knows: which tools are installed and which accounts signed in.
@MainActor enum World {
    static var home = URL(fileURLWithPath: "/nonexistent")
    static var claudeCommand: URL { home.appendingPathComponent(".local/bin/claude") }
    static var claudeInstalled: Bool { FileManager.default.isExecutableFile(atPath: claudeCommand.path) }
    static var signedIn: Set<String> = []
    static var sent: [(agent: String, text: String)] = []
    static var accounts: [String] = []
    static var meters: [String] = []
    static var askNext = false
}

@MainActor final class WorldTransport: NativeAgentTransport {
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        guard World.signedIn.contains(agent) else { throw nativeFailure("\(names[agent] ?? agent) isn't signed in on this synthetic Mac.") }
        let value = saved ?? ProviderIdentity(id: "synthetic-\(agent)-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        World.sent.append((agent, text))
        let reply = World.askNext
            ? "Two good first projects come to mind. Pick one and I'll start.\n<<ASK_JASON {\"question\":\"Which should we make first?\",\"choices\":[\"A tiny game\",\"A reading list\"]}>>"
            : "Hi John! I'm Claude. One thing I'm great at: turning a rough idea into a clear, small plan we can finish together."
        eventHandler?(.delta(reply)); eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func usageDetail() async throws -> ConnectionDetail {
        World.meters.append(agent)
        var value = try await connectionDetail()
        if value.signedIn { value.usage = [UsageWindow(label: "Weekly", remainingPercent: 75, resetsAt: nil)] }
        return value
    }
    func connectionDetail() async throws -> ConnectionDetail {
        World.accounts.append(agent)
        let installed = agent == "claude" ? World.claudeInstalled : agent == "codex"
        let status: ConnectorStatus = World.signedIn.contains(agent) ? .confirmed : .signedOut
        return ConnectionDetail(agent: agent, installed: installed, signedIn: status == .confirmed, account: status == .confirmed ? "synthetic account" : "Not signed in",
                                model: "Provider default", effort: "Provider default", speed: "Provider default", permissions: "Not checked", usage: [], models: [], note: nil, accountStatus: status)
    }
}

/// The official sign-in tool, faked: the test finishes or abandons each sign-in.
@MainActor final class WorldSignIn: SetupSignInConnector {
    var provider: String?
    var progress: ((String) -> Void)?
    var ended: ((SetupSignInEnd) -> Void)?
    var cancels = 0
    func start(_ provider: String, progress: @escaping (String) -> Void, ended: @escaping (SetupSignInEnd) -> Void) -> (started: Bool, reason: String) {
        self.provider = provider; self.progress = progress; self.ended = ended
        progress("Finish signing in in the browser window that opened.")
        return (true, "")
    }
    func confirm() {
        guard let provider else { return }
        World.signedIn.insert(provider)
        let done = ended; self.provider = nil; ended = nil; done?(.confirmed)
    }
    func cancel() { cancels += 1; provider = nil; ended = nil }
}

@main struct OnboardingPolishShotsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        func spin(_ n: Int = 3) { for _ in 0..<n { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) } }
        func wait(_ label: String, _ seconds: Double = 20, _ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline { if condition() { return true }; RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            print("TIMED OUT waiting for " + label); return condition()
        }
        func normalized(_ text: String) -> String { String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
        func has(_ text: String, _ phrase: String) -> Bool { text.contains(normalized(phrase)) }
        let keep = ProcessInfo.processInfo.environment["SILKWIRE_ONBOARDING_SHOTS"]
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("onboarding-shots-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? FileManager.default.removeItem(at: shots) } }
        func text(_ lines: [VNRecognizedTextObservation]) -> String {
            normalized(lines.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " "))
        }
        func capture(_ view: NSView, _ name: String, background: NSColor) -> [VNRecognizedTextObservation] {
            view.layoutSubtreeIfNeeded(); view.display()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return [] }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let drawn = rep.cgImage, let context = CGContext(data: nil, width: drawn.width, height: drawn.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
            var fill = background.cgColor
            view.effectiveAppearance.performAsCurrentDrawingAppearance { fill = background.cgColor }
            context.setFillColor(fill); context.fill(CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            context.draw(drawn, in: CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            guard let image = context.makeImage() else { return [] }
            if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? png.write(to: shots.appendingPathComponent(name + ".png")) }
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            return request.results ?? []
        }
        let setupBackground = NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(srgbRed: 0x1C / 255, green: 0x1C / 255, blue: 0x1F / 255, alpha: 1) : NSColor(srgbRed: 0xFA / 255, green: 0xFA / 255, blue: 0xFA / 255, alpha: 1) }

        // MARK: A fresh synthetic library, home folder and project folder
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("onboarding-polish-" + UUID().uuidString)
        let root = base.appendingPathComponent("Library"), home = base.appendingPathComponent("Home")
        let projects = home.appendingPathComponent("Documents/Projects")
        for folder in [root, home, projects] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try "A tiny synthetic project.\n".write(to: projects.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: base) }
        World.home = home
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        var hiddenProfile = UserProfile(); hiddenProfile.shareIntroduction = false
        try AgentBriefing.save(hiddenProfile)
        try BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder)
        UserIdentity.invalidate()
        SetupModel.shared.reload()
        check(!SetupModel.shared.sharesIntroduction, "synthetic library starts with introduction sharing OFF and notice explicitly acknowledged")
        let environment = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { agent, _ in WorldTransport(agent) }, environment: environment, workspaceSandbox: environment)
        check(store.storageError == nil && SetupModel.shared.shouldAutoPresent(store), "fresh synthetic library: setup opens on its own")

        // The fakes setup uses instead of the real sign-in tool and installer.
        let signIn = WorldSignIn()
        let script = Data("""
        #!/bin/bash
        echo "Synthetic stand-in for Anthropic's installer: writes a stub claude into this fixture's home only."
        mkdir -p "$HOME/.local/bin"
        sleep 8
        printf '#!/bin/sh\\necho synthetic claude\\n' > "$HOME/.local/bin/claude"
        chmod +x "$HOME/.local/bin/claude"
        echo "Installed."
        """.utf8)
        var downloads: [URL] = []
        OnboardingView.testConnector = { signIn }
        OnboardingView.testInstalled = { provider in provider == "claude" ? World.claudeInstalled : provider == "codex" }
        OnboardingView.testInstaller = {
            ConnectorInstaller(fetch: { url, _ in downloads.append(url); return InstallScriptDownload(data: script, finalURL: url, status: 200) },
                               discover: { provider in provider == "claude" ? (World.claudeInstalled ? World.claudeCommand.path : nil) : provider == "codex" ? "/synthetic/bin/codex" : nil },
                               home: home, timeout: 60, refusal: { nil })
        }
        // The isolation sandbox denies security-scoped bookmark creation. Exercise the real
        // folder handler using a plain bookmark only for this exact synthetic project directory.
        OnboardingView.testFolderBookmark = { selected in
            guard selected.path == ProjectLocation.normalizedPath(projects.path) else { throw nativeFailure("Unexpected non-fixture bookmark request") }
            return try selected.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        defer { OnboardingView.testFolderBookmark = nil }
        let driver = OnboardingTestDriver()
        OnboardingView.testDriver = driver

        // MARK: The setup window, offscreen
        let window = NSWindow(contentRect: offscreenRect(width: 960, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        let host = NSHostingView(rootView: OnboardingView(store: store, setup: SetupModel.shared))
        host.frame = NSRect(x: 0, y: 0, width: 960, height: 640)
        window.contentView = host
        spin(6)
        func reading() -> OnboardingTestDriver.Reading { driver.read!() }
        /// Light and dark, the same moment. Returns the OCR text of both.
        func shoot(_ name: String, view: NSView? = nil) -> (light: String, dark: String) {
            var out: [String] = []
            for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                window.appearance = NSAppearance(named: appearance)
                if let sheet = window.attachedSheet { sheet.appearance = NSAppearance(named: appearance) }
                spin(4)
                out.append(text(capture(view ?? host, name + "-" + suffix, background: setupBackground)))
            }
            window.appearance = NSAppearance(named: .aqua); spin(2)
            return (out[0], out[1])
        }
        func both(_ shot: (light: String, dark: String), _ phrase: String) -> Bool { has(shot.light, phrase) && has(shot.dark, phrase) }
        check(wait("setup ready") { driver.read != nil }, "the setup window registered its controls")

        // onboarding-picker-1 (Dec 13 2026): Welcome → Your name → Add a teammate → Connect → step 5,
        // then Start chatting with no project. The same synthetic installer and sign-in tool as before.
        // 1. Welcome
        let welcome = shoot("01-welcome")
        // Beta 16 polish item 1: the welcome's own copy now names "ChatGPT, Claude, Grok, and more." in one line
        // (SetupCopy.welcomeProviders); OnboardingPickerTests keeps the title and body free of names.
        check(both(welcome, "You and your agents") && both(welcome, "One room. Or many."), "welcome: 'You and your agents. One room. Or many.'")
        check(both(welcome, SetupCopy.welcomeProviders) && !has(welcome.light, SetupProvider.openRouter.familiarName) && !has(welcome.dark, SetupProvider.openRouter.familiarName), "welcome names teammates only in its one line, 'ChatGPT, Claude, Grok, and more.'; OpenRouter waits for the picker")
        check(both(welcome, "A few minutes to set up") && !has(welcome.light, "Nothing changes on your Mac") && !has(welcome.light, "Pick a teammate") && !has(welcome.light, "My first project"), "welcome: no blanket Mac promise, no early 'Pick a teammate', no placeholder project")
        check(!has(welcome.light, SetupCopy.finishSettingUp), "welcome: never 'Finish setting up' on the first welcome")
        driver.primary!(); spin()
        // 2. Name
        driver.setName!("John"); spin()
        let nameShot = shoot("02-name")
        check(both(nameShot, "This is how your agents will greet you") && has(nameShot.light, "Add a photo") && has(nameShot.light, "Optional"), "name: the greeting line, and the optional photo")
        driver.primary!(); spin()
        check(reading().step == .team && SetupModel.shared.userName == "John", "name saved as John")
        // 3. Add a teammate: Codex is on this Mac, Claude Code isn't yet.
        check(wait("detection") { reading().states[.chatGPT]?.isFound == true && reading().states[.claude] == .notFound }, "detection: ChatGPT's Codex found, Claude Code not")
        spin(2)
        check(reading().picks == [.chatGPT], "team: what was found is preselected, nothing else")
        let team = shoot("03-team")
        check(both(team, "Found on this Mac") && both(team, "Not found on this Mac") && both(team, "Add with an API key"), "team: each card says what was found")
        check(both(team, "have an account yet") && has(team.light, "ChatGPT") && has(team.light, "OpenRouter"), "team: 'Don't have an account yet?' with provider links")
        check(!has(team.light, "Coming soon") && !has(team.light, "More providers coming"), "team: no coming-soon cards")
        driver.toggle!(.claude); spin(2)
        check(reading().picks == [.claude, .chatGPT] && reading().primaryTitle == "Continue", "team: Claude picked too; Continue")
        driver.primary!(); spin(4)

        // 4. Connect
        check(wait("connect step") { reading().step == .connect }, "on the Connect step")
        let connectStart = shoot("04a-connect-start")
        check(both(connectStart, "Set up Claude") && reading().primaryTitle == "Continue" && !reading().primaryEnabled, "connect: only the card can start setup")
        check(!has(connectStart.light, "Skip for now") && !has(connectStart.light, "Signed out"), "connect: no 'Skip for now', no 'Signed out' before a first sign-in")
        // Set up Claude: Claude Code is missing, so the install sheet comes first.
        driver.setUp!(.claude)
        check(wait("install sheet") { window.attachedSheet != nil }, "Set up Claude opens the install sheet; nothing downloaded yet")
        check(downloads.isEmpty, "consent first: nothing was downloaded before Install")
        if let sheet = window.attachedSheet, let content = sheet.contentView {
            let sheetShot = shoot("04b-install-sheet", view: content)
            check(both(sheetShot, "Install Claude Code") && both(sheetShot, "Anthropic's official installer for Claude Code") && both(sheetShot, "no admin password"), "sheet: two plain lines")
            check(both(sheetShot, "What gets installed") && both(sheetShot, "Cancel") && !has(sheetShot.light, "claude.ai/install.sh"), "sheet: the address and paths are folded under 'What gets installed?'; Cancel shows")
        }
        do {
            let expanded = NSHostingView(rootView: InstallConsentView(plan: .claude, install: {}, cancel: {}, expanded: true))
            expanded.frame = NSRect(origin: .zero, size: expanded.fittingSize)
            let holder = NSWindow(contentRect: offscreenRect(width: expanded.frame.width, height: expanded.frame.height), styleMask: [.borderless], backing: .buffered, defer: false)
            holder.isReleasedWhenClosed = false; holder.contentView = expanded; holder.orderBack(nil); spin(3)
            var texts: [String] = []
            for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                holder.appearance = NSAppearance(named: appearance); spin(3)
                texts.append(text(capture(expanded, "04c-install-sheet-what-gets-installed-" + suffix, background: setupBackground)))
            }
            check(texts.allSatisfy { has($0, "claude.ai/install.sh") && has($0, "Shell profile") && has($0, "Anthropic's terms") }, "sheet expanded: URL, paths, shell profile and terms are all there")
            check(texts.allSatisfy { has($0, "Cancel") && has($0, "Install") } && expanded.fittingSize.height < 640, "sheet expanded: Cancel and Install stay pinned and visible (sheet \(Int(expanded.fittingSize.height)) points tall)")
            holder.orderOut(nil)
        }
        driver.confirmInstall!()
        spin(8)
        let installing = shoot("04d-installing")
        check(both(installing, "Connecting") && reading().states[.claude]?.isBusy == true, "connect: Claude shows Connecting while the installer runs")
        check(downloads == [URL(string: "https://claude.ai/install.sh")!], "the stand-in installer was asked for Anthropic's official address only")
        check(wait("install finished and re-checked", 30) { World.claudeInstalled && !store.connectionsLoading && reading().states[.claude]?.isFound == true }, "the installer finished and Claude is found")
        spin(4)
        let installed = shoot("04e-claude-installed")
        check(both(installed, "Connect Claude") && reading().states[.claude]?.isReady == false, "connect: installing never signs in; Connect Claude (found now) is the person's next press")

        // Sign in to Claude.
        driver.setUp!(.claude); spin(3)
        let signingIn = shoot("04f-claude-signing-in")
        check(both(signingIn, "Connecting") && both(signingIn, "Cancel") && !reading().primaryEnabled && reading().reason == "Connect at least one teammate to continue.", "connect: Connecting… with Cancel; the main button waits and says why")
        signIn.confirm()
        check(wait("Claude confirmed") { reading().states[.claude]?.isReady == true && !store.connectionsLoading }, "Claude's sign-in was confirmed by the (fake) official tool")
        spin(4)
        let claudeIn = shoot("04g-claude-ready")
        check(both(claudeIn, "Claude is ready to work with you") && reading().primaryTitle == "Continue" && reading().primaryEnabled, "connect: one ready → one 'Continue' to step 5")

        // Start Codex's sign-in, then cancel it.
        driver.setUp!(.chatGPT); spin(3)
        check(reading().states[.chatGPT]?.isBusy == true && reading().primaryEnabled, "connect: another sign-in does not block a ready teammate")
        check(wait("ChatGPT reached sign-in") { signIn.provider == "codex" }, "ChatGPT sign-in really began")
        let codexReads = World.accounts.filter { $0 == "codex" }.count
        driver.cancel!(.chatGPT); spin(4)
        check(codexReads == 1 && reading().states[.claude]?.isReady == true, "Claude stays ready after ChatGPT cancellation")
        store.refreshConnections()
        store.refreshUsage()
        check(wait("post-cancel refresh") { !store.connectionsLoading && !store.usageLoading }, "post-cancel checks finish")
        check(signIn.cancels == 1 && reading().states[.chatGPT]?.isReady == false && reading().states[.chatGPT]?.isBusy == false, "Codex's sign-in was cancelled")
        let codexCancelled = shoot("04h-codex-cancelled-start-with-claude")
        check(both(codexCancelled, "Continue") && reading().primaryTitle == "Continue" && reading().primaryEnabled, "REQUIRED: Continue (on to Start chatting with Claude) is offered")
        check(both(codexCancelled, "Connect ChatGPT") && !has(codexCancelled.light, "Sign in again") && !has(codexCancelled.light, "Install Codex"), "connect: ChatGPT (its app still here) offers Connect again; never 'Sign in again', no reinstall")
        check(reading().secondaryTitles == ["Back"] && !has(codexCancelled.light, "Continue setup"), "connect: no 'Continue setup' on the ready screen")
        check(World.sent.isEmpty, "nothing was sent during setup")
        driver.primary!(); spin(4)
        check(reading().step == .project && reading().primaryTitle == "Start chatting" && reading().primaryEnabled, "step 5 of 5: Start chatting, nothing required")
        driver.primary!(); spin(6)

        // MARK: 5. The first room: no project, no folder, nothing sent
        check(SetupModel.shared.state.completed, "setup finished")
        check(!SetupModel.shared.sharesIntroduction && !AgentBriefing.loadProfile().shareIntroduction, "onboarding completion preserves introduction sharing OFF")
        let project = store.activeProject
        check(store.projects.count == 1 && project?.connectedFolders.isEmpty == true && project?.destination == nil && project?.brief == nil, "REQUIRED: Start chatting needs no project, folder or file grant (the library's own folder-free container holds the room)")
        check(store.conversation.focusedAgent == "claude" && store.conversation.title == "Claude · one on one", "the first room is a one-on-one with Claude")
        check(store.conversation.draft.isEmpty && World.sent.isEmpty, "REQUIRED: opening the room sent nothing and wrote nothing in the box")
        check(wait("Claude connected", 20) { !store.connecting && store.seats["claude"]?.state == "connected" }, "Claude connects in the first room")
        store.setDraft("Hi Claude, I'm John! What could we make first?", for: store.conversation.id)
        SilkwireDefaults.store.set(ThemeChoice.parchment.rawValue, forKey: ThemeChoice.storageKey)
        let roomWindow = NSWindow(contentRect: offscreenRect(width: 1240, height: 780), styleMask: [.titled], backing: .buffered, defer: false)
        roomWindow.isReleasedWhenClosed = false; roomWindow.orderBack(nil)
        struct RoomReading {
            let theme, screen, sidebar, header: String
        }
        func roomShot(_ name: String, sidebarWidth: CGFloat? = nil) -> [RoomReading] {
            let previous = ConversationView.sidebarWidthForScreenshots
            ConversationView.sidebarWidthForScreenshots = sidebarWidth
            defer { ConversationView.sidebarWidthForScreenshots = previous }
            var readings: [RoomReading] = []
            for (theme, appearance, suffix) in [(ThemeChoice.parchment, NSAppearance.Name.aqua, "light"), (.midnight, .darkAqua, "dark")] {
                SilkwireDefaults.store.set(theme.rawValue, forKey: ThemeChoice.storageKey)
                roomWindow.appearance = NSAppearance(named: appearance)
                let room = NSHostingView(rootView: ConversationView(store: store, notifications: CompletionNotifications()).frame(width: 1240, height: 780))
                room.frame = NSRect(x: 0, y: 0, width: 1240, height: 780)
                roomWindow.contentView = room; spin(10)
                let lines = capture(room, name + "-" + suffix, background: SilkwireTheme.windowNSColor)
                // Vision measures from the bottom left. Read the first card and room header
                // separately so neither the usage footer nor a message can supply the name.
                let edge = (sidebarWidth ?? SidebarLayout.openingWidth) / room.bounds.width
                let sidebar = text(lines.filter { $0.boundingBox.midX < edge && $0.boundingBox.midY > 0.5 })
                let header = text(lines.filter { $0.boundingBox.midX >= edge && (1 - $0.boundingBox.midY) * room.bounds.height < 125 })
                print("\(name)-\(suffix) OCR: sidebar=\(sidebar) header=\(header)")
                readings.append(RoomReading(theme: suffix, screen: text(lines), sidebar: sidebar, header: header))
            }
            return readings
        }
        let draft = roomShot("05a-first-room-typed")[0].screen
        check(has(draft, "Hi Claude, I'm John") && !has(draft, "My first project"), "first room: what John typed is in the box; no placeholder project name")
        store.send()
        check(wait("Claude replied") { store.conversation.messages.contains { $0.author == "Claude" && $0.state == "completed" } && !store.busy }, "REQUIRED: Claude replies in the first room")
        let sentByJason = store.conversation.messages.first { $0.author == ReplyScroll.userAuthor }?.text ?? ""
        check(sentByJason.hasPrefix("Hi Claude, I'm John! ") && World.sent.contains { $0.agent == "claude" && $0.text.contains("Hi Claude, I'm John!") } && !World.sent.contains { $0.text.contains("Hi , I'm") }, "REQUIRED: the sent greeting addresses Claude (what Claude received starts 'Hi Claude, I'm John!', never 'Hi , I'm John!')")
        check(World.sent.allSatisfy { $0.agent == "claude" }, "only Claude was sent the message")
        spin(4)
        let reply = roomShot("05b-first-room-claude-replied")
        check(reply.allSatisfy { has($0.screen, "I'm Claude") }, "first room: Claude's reply is on screen")
        check(!store.isTeammateAdded("codex") && store.addedTeammates == ["claude"] && TeammatesEmptyView.listMembers(store) == ["claude"], "Settings lists Claude alone after cancellation")
        let add = StoreProviderSetupSource(store: store, scanner: { ProviderScan(claudeCode: World.claudeCommand.path, codexCLI: "/synthetic/bin/codex") })
        add.detect()
        check(add.state(.chatGPT) == .found(note: ProviderFinding.codexCLI.label) && add.toolPresent("codex"), "Add a teammate still offers the installed ChatGPT tool as found")
        check(!store.connectionDetails.contains { $0.agent == "codex" } && World.accounts.filter { $0 == "codex" }.count == codexReads && !World.meters.contains("codex") && World.meters.contains("claude"), "no further account or usage requests for ChatGPT")
        check(reply.allSatisfy { !has($0.screen, "Sign in again") } && store.participants == ["claude"], "sidebar: never 'Sign in again'; Codex, never connected, isn't put in the room (onboarding-picker-1)")
        let rows = UsageRow.rows(store.usageBook, connected: { store.usageKnowsConnected($0) }, added: { store.isTeammateAdded($0) }, now: Date())
        check(rows.map(\.provider.id) == ["anthropic"] && reply.allSatisfy { has($0.screen, "Anthropic") && !has($0.screen, "OpenAI") }, "the sidebar shows only the Anthropic reading")
        // Chats is the saved container. Its card's Project row reads "My Project" (sidebar build, item 6), never "Chats".
        let saved = store.conversations.first { $0.id == store.conversation.id }
        check(project?.folderFreeChats == true && project?.name == "Chats" && saved?.projectID == project?.id,
              "the first room belongs to the folder-free Chats container")
        for region in reply {
            check(has(region.sidebar, "Agents & Rooms") && has(region.sidebar, "Claude") && has(region.header, "Claude · one on one"),
                  "\(region.theme): sidebar and room header identify the same Claude chat")
            check(["Silkwire", "My first project", "Chats"].allSatisfy { !has(region.sidebar, $0) && !has(region.header, $0) },
                  "\(region.theme): no placeholder or internal project heading in the sidebar or header")
            check(store.status == RoomReplySummary.completedStatus && has(region.header, "All replies received"),
                  "\(region.theme) header: 'All replies received' once Claude has answered and nothing waits")
        }

        // A question waiting on you: header and sidebar must agree.
        World.askNext = true
        store.setDraft("What could we make first?", for: store.conversation.id)
        store.send()
        check(wait("question arrived") { JasonAsks.openCount(store.conversation.messages) == 1 && !store.busy }, "Claude asked a question")
        let activity = store.sidebarRoomActivity(store.conversation).steady
        check(activity.light == .waiting && activity.detail == "Waiting on you: Claude", "sidebar: 'Waiting on you: Claude'")
        check(store.status == RoomReplySummary.completedStatus && !RoomReplySummary.showsCompleted(status: store.status, openAsks: 1), "the turn's status is 'All replies received', but the header rule holds it back while a question is open")
        spin(4)
        // The narrow row reserves space for the unread count and can shorten the status.
        // Also require the full wording where it fits, with the same question still open.
        for width in [nil, CGFloat(350)] {
            let label = width == nil ? "default" : "wide"
            let question = roomShot("05c-question-waiting-on-you" + (width == nil ? "" : "-wide"), sidebarWidth: width)
            for region in question {
                let tag = "\(label) \(region.theme)"
                check(has(region.screen, "Which should we make first?") && has(region.header, "Claude · one on one"),
                      "\(tag): Claude’s question is visible in the open room")
                check(!has(region.screen, "All replies received"),
                      "\(tag) header: no 'All replies received' while a question waits on you")
                // Sidebar build (item 5): a row is one line; the waiting question and the unread
                // count are badges on it (and in what it says aloud), never a second line.
                let rowStatus = store.sidebarRoomActivity(store.conversation).steady
                check(!has(region.sidebar, "Waiting on you") && !has(region.sidebar, "2 unread") && rowStatus.light == .waiting && rowStatus.unreadCount == 2
                      && rowStatus.rowSpoken.contains("2 unread replies"),
                      "\(tag) sidebar: waiting status and intact unread count, as badges on the row's one line (\(rowStatus.rowSpoken))")
            }
        }

        roomWindow.orderOut(nil); window.orderOut(nil)
        print("Screenshots: " + shots.path)
        print("\nOnboardingPolishShotsTests: \(checks) checks, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
