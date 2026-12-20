import AppKit
import Foundation
import SwiftUI
import Vision

// Add a teammate: pictures from the app's own views, in Midnight and Parchment, for comparison with
// the Dec 1 previews. Fixture team only (made-up "Booking app"; Hedy is a fixture remote record);
// every OpenRouter call goes to an in-process stub with a dummy key. Every window is parked off
// screen by AgentTestOffscreen; nothing on the real screen is captured.
//
// Pictures, per theme:
//   teammates-header     Settings › Teammates: the green Add a teammate button (no menu)
//   add-yours            Add a teammate with this team: Claude, Codex, Grok, Eve (this Mac), Hedy (remote)
//   add-first-visit      Add a teammate for someone new: nothing added yet
//   openclaw-choice      after the OpenClaw tile: on this Mac, or on another computer
//   openrouter-enter-key the OpenRouter sheet as it opens: "Your step: Enter your key"
//   openrouter-checked   after a successful Check: "Key checked" and "Chat is on"
// Where they go: SILKWIRE_ADD_TEAMMATE_SHOTS=<folder>; else, in a sealed run, <checkout>/output/add-teammate-shots.

@MainActor private final class AddShotDriver: ComputerDriving {
    var backendName: String { "shot fixture" }
    var lastSyntheticEvent: Date { .distantPast }
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: nil, bundleID: nil, windowTitle: nil) }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { throw nativeFailure("shot fixture does not capture the screen") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { throw nativeFailure("shot fixture does not drive the Mac") }
}

@MainActor private final class AddShotsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-add-teammate-shots-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Shots fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class AddShotsRouter: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        let json = url.path == "/api/v1/models/user"
            ? #"{"data":[{"id":"example/writer","name":"Writer (fixture)","architecture":{"input_modalities":["text"],"output_modalities":["text"]}}]}"#
            : #"{"model":"example/writer","choices":[{"finish_reason":"stop"}],"usage":{"server_tool_use":{"web_search_requests":0},"cost":0.0001}}"#
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class AddShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct AddTeammateShotsTests {
    @MainActor static func main() async throws {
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
        let keep: String? = environment["SILKWIRE_ADD_TEAMMATE_SHOTS"] ?? environment["SILKWIRE_SOURCE_CHECKOUT"].map { $0 + "/output/add-teammate-shots" }
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("add-teammate-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? files.removeItem(at: shots) } }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("AddTeammateShots-" + UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        AgentBriefing.folderOverride = base.appendingPathComponent("About You", isDirectory: true)
        SetupModel.folderOverride = base.appendingPathComponent("Setup", isDirectory: true)
        SetupModel.shared.reload()
        TeammateAvatarPictures.folderOverride = base.appendingPathComponent("Teammate Avatars", isDirectory: true)
        TeammateAvatarPictures.shared.forgetCache()

        let fixed = Date(timeIntervalSince1970: 1_795_294_800)
        let hedy = RemoteOpenClawConnection(name: "Hedy", host: "", user: "", localPort: 0, privateKeyPath: "", knownHostsPath: "", personalEndpoint: "wss://hedy.synthetic.invalid/")
        defer { RemoteOpenClawCatalog.records = [] }

        /// A fixture library: "yours" is this team (Grok set up, Eve on this Mac, Hedy remote);
        /// otherwise someone new (Claude and Codex seats only, nothing added).
        func openStore(_ name: String, yours: Bool) throws -> ConversationStore {
            let root = base.appendingPathComponent(name, isDirectory: true)
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            RemoteOpenClawCatalog.records = yours ? [hedy] : []
            var project = Project(); project.name = "Booking app"; project.autoPlaceholder = false; project.expanded = true
            project.participants = yours ? ["eve", "claude", "codex", "grok"] : ["claude", "codex"]
            var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"
            team.roomMembers = project.participants + (yours ? [hedy.agent] : [])
            if yours { team.remoteParticipants = [hedy.agent] }
            var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.backgroundRoom = false
            preferences.grok.created = yours
            if yours { preferences.localOpenClawDisplayName = "Eve" }
            var workspace = ConversationWorkspace(activeID: team.id, conversations: [team], projects: [project], preferences: preferences)
            workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
            let env = WorkspaceEnvironment(staging: true, library: root)
            let store = ConversationStore(directory: root, transportFactory: { _, _ in AddShotsTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
            guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
            RemoteOpenClawCatalog.records = yours ? [hedy] : []
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [AddShotsRouter.self]
            var keys: [UUID: String] = [:]
            store.openRouter = OpenRouterClient(session: URLSession(configuration: config), read: { id in
                guard let key = keys[id] else { throw nativeFailure("No dummy key.") }; return key
            }, write: { keys[$0] = $1 })
            return store
        }
        func detail(_ agent: String, status: ConnectorStatus = .confirmed) -> ConnectionDetail {
            ConnectionDetail(agent: agent, installed: true, signedIn: status == .confirmed, account: "Fixture account (test data)", model: "", effort: "", speed: "",
                             permissions: "", usage: [], models: [], checkedAt: fixed.addingTimeInterval(-300), accountStatus: status)
        }
        func seed(_ store: ConversationStore, yours: Bool) {
            RemoteOpenClawCatalog.records = yours ? [hedy] : []
            // Seat names are app-wide (one library per app); two fixture stores take turns.
            LocalOpenClawSeat.activate(store.preferences); GrokSeat.activate(store.preferences.grok)
            store.connectionDetails = yours ? [detail("eve"), detail("claude"), detail("codex"), detail("grok"), detail(hedy.agent, status: .unavailable)] : []
            store.connectionsCheckedAt = yours ? fixed.addingTimeInterval(-300) : nil
        }

        let defaults = SilkwireDefaults.store
        let savedTheme = defaults.object(forKey: ThemeChoice.storageKey)
        defer { defaults.set(savedTheme, forKey: ThemeChoice.storageKey) }

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is AddShotWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func capture(_ view: NSView, _ name: String, crop: CGRect? = nil) -> String {
            view.layoutSubtreeIfNeeded(); view.display()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "" }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let image = bitmap.cgImage else { return "" }
            let width = image.width, height = image.height
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return "" }
            var background = SettingsInk.page.resolveCG(view)
            (view.window?.effectiveAppearance ?? view.effectiveAppearance).performAsCurrentDrawingAppearance {
                background = (view.window?.backgroundColor ?? SilkwireTheme.windowNSColor).usingColorSpace(.sRGB)?.cgColor ?? background
            }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard var flat = context.makeImage() else { return "" }
            if let crop {
                let scale = CGFloat(width) / view.bounds.width
                if let piece = flat.cropping(to: CGRect(x: crop.minX * scale, y: crop.minY * scale, width: crop.width * scale, height: crop.height * scale)) { flat = piece }
            }
            if let png = NSBitmapImageRep(cgImage: flat).representation(using: .png, properties: [:]) { try? png.write(to: shots.appendingPathComponent(name + ".png")) }
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: flat).perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " | ")
        }
        func mount<V: View>(_ view: V, size: NSSize, appearance: NSAppearance?) -> (AddShotWindow, NSHostingView<AnyView>) {
            let host = NSHostingView(rootView: AnyView(view.environment(\.silkwireFixedNow, fixed)))
            host.appearance = appearance
            host.frame = NSRect(origin: .zero, size: size)
            let window = AddShotWindow(contentRect: host.bounds, styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.appearance = appearance; window.titlebarAppearsTransparent = true
            window.backgroundColor = NSColor(SettingsInk.page)
            window.contentView = host
            window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            for _ in 0..<6 { host.layoutSubtreeIfNeeded(); pump(0.25) }
            return (window, host)
        }
        func unmount(_ window: NSWindow) { window.orderOut(nil); window.contentView = nil; window.close(); pump(0.2) }

        let yoursStore = try openStore("yours", yours: true)
        defer { yoursStore.shutdown() }
        let freshStore = try openStore("fresh", yours: false)
        defer { freshStore.shutdown() }
        let permissionsRoot = base.appendingPathComponent("permissions", isDirectory: true)
        try files.createDirectory(at: permissionsRoot, withIntermediateDirectories: true)
        let permissionsCenter = ComputerControlCenter.open(library: permissionsRoot.appendingPathComponent("Computer Control", isDirectory: true), driver: AddShotDriver(), live: false)
        let permissionsEnv = WorkspaceEnvironment(staging: true, library: permissionsRoot)
        let permissionsStore = ConversationStore(directory: permissionsRoot, transportFactory: { _, _ in AddShotsTransport() }, environment: permissionsEnv, workspaceSandbox: permissionsEnv, computer: permissionsCenter, sqlite: false)
        defer { permissionsStore.shutdown() }
        guard permissionsStore.storageError == nil, permissionsStore.computer != nil else { throw nativeFailure("permissions fixture did not open") }
        var taken: [String] = []
        let pageSize = NSSize(width: 944, height: 820) // the Dec 1 previews' width

        let themes: [(name: String, choice: ThemeChoice, appearance: NSAppearance.Name)] = [("midnight", .midnight, .darkAqua), ("parchment", .parchment, .aqua)]
        for theme in themes {
            let appearance = NSAppearance(named: theme.appearance)
            defaults.set(theme.choice.rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = appearance
            pump(0.3)

            seed(yoursStore, yours: true)
            let (headerWindow, headerHost) = mount(TeammatesSettingsView(store: yoursStore, selected: .constant("all"), checksConnections: false), size: NSSize(width: 1000, height: 420), appearance: appearance)
            seed(yoursStore, yours: true); pump(0.3)
            let header = capture(headerHost, "\(theme.name)-teammates-header", crop: CGRect(x: 0, y: 0, width: 1000, height: 150))
            taken.append("\(theme.name)-teammates-header")
            check(header.contains("Add a teammate") && !header.contains("Add teammate…"), "\(theme.name) Teammates: one Add a teammate button, no menu (read: \(header.prefix(240)))")
            unmount(headerWindow)

            seed(yoursStore, yours: true)
            var actions: [AddTeammateAction] = []
            let (yoursWindow, yoursHost) = mount(AddTeammatePage(store: yoursStore, back: {}, perform: { actions.append($0) }), size: pageSize, appearance: appearance)
            let yours = capture(yoursHost, "\(theme.name)-add-yours")
            taken.append("\(theme.name)-add-yours")
            // onboarding-picker-1: the same picker as setup, familiar names, homepages A-Z, OpenClaw's own row.
            for word in ["Add a teammate", "Claude", "ChatGPT", "Grok", "OpenRouter", "OpenClaw agent", "Add an OpenClaw agent", "have an account yet"] {
                check(yours.contains(word), "\(theme.name) your setup: \u{201C}\(word)\u{201D} drawn")
            }
            check(yours.contains("Eve") && yours.contains("Hedy"), "\(theme.name) your setup: the OpenClaw row names Eve and Hedy")
            check(!yours.contains("Hermes") && !yours.contains("Future") && !yours.contains("Coming soon") && !yours.contains("web search"), "\(theme.name) your setup: no Future or Coming soon tiles, no web-search block")
            check(!yours.contains("Set up Claude") && !yours.contains("Set up Grok"), "\(theme.name) your setup: nothing is preselected from Teammates")
            unmount(yoursWindow)

            seed(freshStore, yours: false)
            let (freshWindow, freshHost) = mount(AddTeammatePage(store: freshStore, back: {}, perform: { actions.append($0) }), size: pageSize, appearance: appearance)
            let fresh = capture(freshHost, "\(theme.name)-add-first-visit")
            taken.append("\(theme.name)-add-first-visit")
            check(fresh.contains("Grok") && fresh.contains("Add an OpenClaw agent") && fresh.contains("OpenRouter") && fresh.contains("Add with an API key"), "\(theme.name) first visit: every provider offered; OpenRouter adds with an API key")
            check(!fresh.contains("On your team:"), "\(theme.name) first visit: no OpenClaw agent listed yet")
            unmount(freshWindow)
            seed(yoursStore, yours: true)

            let (choiceWindow, choiceHost) = mount(AddTeammateOpenClawSheet(store: yoursStore, team: AddTeammateTeam(store: yoursStore), cancel: {}, perform: { actions.append($0) }), size: NSSize(width: 640, height: 360), appearance: appearance)
            let choice = capture(choiceHost, "\(theme.name)-openclaw-choice")
            taken.append("\(theme.name)-openclaw-choice")
            check(choice.contains("On this Mac") && choice.contains("On another computer") && choice.contains("Connect another computer") && choice.contains("Cancel"), "\(theme.name) OpenClaw choice: both places and Cancel (read: \(choice.prefix(240)))")
            unmount(choiceWindow)

            let enter = OpenRouterSetupModel(store: yoursStore)
            let (enterWindow, enterHost) = mount(OpenRouterSetupView(store: yoursStore, model: enter, done: {}), size: NSSize(width: 480, height: 470), appearance: appearance)
            let enterText = capture(enterHost, "\(theme.name)-openrouter-enter-key")
            taken.append("\(theme.name)-openrouter-enter-key")
            check(enterText.contains("Enter your key") && !enterText.contains("is set up"), "\(theme.name) OpenRouter opens on Your step: Enter your key (read: \(enterText.prefix(240)))")
            check(enterText.contains("fraction of a cent"), "\(theme.name) OpenRouter keeps the fraction-of-a-cent line")
            unmount(enterWindow)

            let checkedModel = OpenRouterSetupModel(store: yoursStore)
            checkedModel.key = "sk-or-v1-dummy-fixture-key"; checkedModel.name = "Guide writer"; checkedModel.job = "Writes the booking guide"
            await checkedModel.browse()?.value
            await checkedModel.check()?.value
            check(checkedModel.checked, "\(theme.name) stubbed Check succeeded")
            let (checkedWindow, checkedHost) = mount(OpenRouterSetupView(store: yoursStore, model: checkedModel, done: {}), size: NSSize(width: 480, height: 760), appearance: appearance)
            let checkedText = capture(checkedHost, "\(theme.name)-openrouter-checked")
            taken.append("\(theme.name)-openrouter-checked")
            check(checkedText.contains("Key checked") && checkedText.contains("Chat is on"), "\(theme.name) after Check: Key checked and Chat is on (read: \(checkedText.prefix(300)))")
            checkedModel.cancel()
            unmount(checkedWindow)
            check(actions.isEmpty, "\(theme.name) drawing clicked nothing")
            check((yoursStore.preferences.openRouterSeats ?? []).isEmpty, "\(theme.name) no OpenRouter teammate saved by drawing")

            SettingsNavigation.shared.show(.permissions)
            let (permissionsWindow, permissionsHost) = mount(
                UnifiedSettingsView(store: permissionsStore, notifications: CompletionNotifications(), liveChecks: false, size: CGSize(width: 1184, height: 2200)),
                size: NSSize(width: 1184, height: 2200), appearance: appearance)
            let permissions = capture(permissionsHost, "\(theme.name)-permissions")
            taken.append("\(theme.name)-permissions")
            // Vision sometimes splits “your” into two overlapping observations.
            let subtitle = permissions.replacingOccurrences(of: "What you | ur teammates", with: "What your teammates")
            check(permissions.contains("Permissions") && subtitle.contains("What your teammates can do") && permissions.contains("Web access"),
                  "\(theme.name) Permissions: title, subtitle and Web access (read: \(permissions.prefix(280)))")
            unmount(permissionsWindow)
            SettingsNavigation.shared.show(.teammates, teammate: "all")
        }
        NSApplication.shared.appearance = nil
        try (taken.joined(separator: "\n") + "\n").write(to: shots.appendingPathComponent("pictures.txt"), atomically: true, encoding: .utf8)
        print("Pictures in \(shots.path): \(taken.count)")
        print("AddTeammateShotsTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}

private extension Color {
    @MainActor func resolveCG(_ view: NSView) -> CGColor {
        var out = CGColor(gray: 0, alpha: 1)
        view.effectiveAppearance.performAsCurrentDrawingAppearance { out = NSColor(self).usingColorSpace(.sRGB)?.cgColor ?? out }
        return out
    }
}
