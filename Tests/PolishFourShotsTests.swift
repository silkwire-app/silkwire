import AppKit
import Foundation
import SwiftUI
import Vision

// Polish 4 (Jason, Dec 1): pictures from the app's own views, in Midnight and Parchment, with a
// synthetic library (a made-up "Booking app" Project; never Jason's data). No provider is contacted.
// Every window is parked off screen by AgentTestOffscreen and drawn from its own views; nothing on
// the real screen is captured. The clock is fixed (\.silkwireFixedNow), so two runs draw the same.
//
// Pictures, per theme:
//   row-hovered       a teammate's reply with the pointer over it: logo avatar, name only, Copy + Share
//   row-resting       the same reply without the pointer (the actions fade out)
//   room              the room window (sidebar + room), 1500 × 900
//   sidebar           the sidebar cut from that window: logo avatars, Hedy's own picture, no connectors
//   settings-general  Settings › General (title above the page)
//   settings-aboutYou Settings › About you (title above the page)
//   settings-hedy     Settings › Teammates › Hedy: her own picture, Change avatar… and Reset
// Where they go: SILKWIRE_POLISH_SHOTS=<folder>; else, in a sealed run (SILKWIRE_SOURCE_CHECKOUT set),
// <checkout>/output/polish-4-shots; else a temporary folder that is removed afterwards.

@MainActor private final class PolishFourShotsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-polish4-shots-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Shots fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class PolishFourShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct PolishFourShotsTests {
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
        let keep: String? = environment["SILKWIRE_POLISH_SHOTS"] ?? environment["SILKWIRE_SOURCE_CHECKOUT"].map { $0 + "/output/polish-4-shots" }
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("polish4-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? files.removeItem(at: shots) } }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("PolishFourShots-" + UUID().uuidString)
        let root = base.appendingPathComponent("Library")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        SetupModel.shared.reload()
        var profile = UserProfile(); profile.preferredName = "Robin"; profile.about = "I run a small bike repair co-op and I'm building the app our members use to book repairs."
        profile.shareIntroduction = true
        try AgentBriefing.save(profile)
        TeammateAvatarPictures.folderOverride = root.appendingPathComponent("Teammate Avatars", isDirectory: true)
        TeammateAvatarPictures.shared.forgetCache()

        // Hedy, a remote teammate in the team room, with a synthetic picture of her own (two flat
        // colors, generated here; no personal picture is read).
        let hedy = RemoteOpenClawConnection(name: "Hedy", host: "", user: "", localPort: 0, privateKeyPath: "", knownHostsPath: "", personalEndpoint: "wss://hedy.synthetic.invalid/")
        RemoteOpenClawCatalog.records = [hedy]
        defer { RemoteOpenClawCatalog.records = [] }
        // Drawn with Core Graphics (NSBitmapImageRep.setColor leaves pixels empty in the sealed sandbox).
        guard let context = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw nativeFailure("no drawing context for Hedy's picture") }
        for step in 0..<128 {
            let t = CGFloat(step) / 128
            context.setFillColor(red: 0.15 + 0.6 * t, green: 0.55 - 0.25 * t, blue: 0.75, alpha: 1)
            context.fill(CGRect(x: step, y: 0, width: 1, height: 128))
        }
        guard let drawn = context.makeImage(), let png = NSBitmapImageRep(cgImage: drawn).representation(using: .png, properties: [:]) else { throw nativeFailure("no PNG for Hedy's picture") }
        let picture = base.appendingPathComponent("synthetic-hedy.png")
        try png.write(to: picture)
        try TeammateAvatarPictures.shared.change(hedy.agent, from: picture)

        let fixed = Date(timeIntervalSince1970: 1_795_294_800)
        var project = Project(); project.name = "Booking app"; project.participants = ["eve", "claude", "codex", "grok"]; project.autoPlaceholder = false; project.expanded = true
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"; team.remoteParticipants = [hedy.agent]
        team.roomMembers = ["eve", "claude", "codex", "grok", hedy.agent]
        var ask = Message(author: ReplyScroll.userAuthor, text: "Can the booking form hold a member's slot while they confirm?", state: "sent", createdAt: fixed.addingTimeInterval(-9 * 60))
        ask.unread = nil
        var reply = Message(author: "Claude", text: "Yes. The form keeps the slot for ten minutes while the member confirms, then lets it go so someone else can book it.",
                            state: "completed", createdAt: fixed.addingTimeInterval(-8 * 60))
        reply.detail = "Selected: fixture-claude-model. Ran: fixture-claude-model · Fast"; reply.replyModel = "fixture-claude-model"
        var codex = Message(author: "Codex", text: "I added the hold to the booking API and a test for the ten-minute release.", state: "completed", createdAt: fixed.addingTimeInterval(-6 * 60))
        codex.detail = "Ran: fixture-codex-model · High"; codex.replyModel = "fixture-codex-model"
        team.messages = [ask, reply, codex]
        var claudeRoom = Conversation(); claudeRoom.projectID = project.id; claudeRoom.title = "Claude"; claudeRoom.recipient = "claude"; claudeRoom.focusedAgent = "claude"
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.backgroundRoom = false
        preferences.grok.created = true  // Grok is in the Project, so the library must say Grok was set up
        preferences.lastReplyModels = ["claude": "fixture-claude-model", "codex": "fixture-codex-model"]
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team, claudeRoom], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in PolishFourShotsTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        RemoteOpenClawCatalog.records = [hedy]
        UnifiedSettingsView.revisionForScreenshots = "polish4"
        check(store.conversation.messages.count == 3, "the synthetic room has its three messages")

        let defaults = SilkwireDefaults.store
        let savedTheme = defaults.object(forKey: ThemeChoice.storageKey)
        defer { defaults.set(savedTheme, forKey: ThemeChoice.storageKey) }

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is PolishFourShotWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        /// The view flattened onto its window's background, saved as <name>.png (optionally cut to
        /// `crop`, in points from the top left), and the text OCR reads in it.
        func capture(_ view: NSView, _ name: String, crop: CGRect? = nil) -> String {
            view.layoutSubtreeIfNeeded(); view.display()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "" }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let image = bitmap.cgImage else { return "" }
            let width = image.width, height = image.height
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return "" }
            var background = SilkwireTheme.windowNSColor.cgColor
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
        func mount<V: View>(_ view: V, size: NSSize, appearance: NSAppearance?) -> (PolishFourShotWindow, NSHostingView<AnyView>) {
            let host = NSHostingView(rootView: AnyView(view.environment(\.silkwireFixedNow, fixed)))
            host.appearance = appearance
            host.frame = NSRect(origin: .zero, size: size)
            let window = PolishFourShotWindow(contentRect: host.bounds, styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.appearance = appearance; window.titlebarAppearsTransparent = true
            window.backgroundColor = SilkwireTheme.windowNSColor
            window.contentView = host
            window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            for _ in 0..<6 { host.layoutSubtreeIfNeeded(); pump(0.25) }
            return (window, host)
        }
        func unmount(_ window: NSWindow) { window.orderOut(nil); window.contentView = nil; window.close(); pump(0.2) }
        func share(_ message: Message) -> MessageShareContext {
            MessageShareContext(room: team.id, message: message.id, author: message.author, at: message.createdAt, destinations: { [] }, share: { _, _ in }, roomTitle: { "Collaboration" })
        }

        var taken: [String] = []
        let themes: [(name: String, choice: ThemeChoice, appearance: NSAppearance.Name)] = [("midnight", .midnight, .darkAqua), ("parchment", .parchment, .aqua)]
        for theme in themes {
            let appearance = NSAppearance(named: theme.appearance)
            defaults.set(theme.choice.rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = appearance
            pump(0.6)

            // A reply with the pointer over it, and the same reply at rest.
            let stored = store.conversation.messages[1]
            for hovered in [true, false] {
                TranscriptMessageRow.hoverForScreenshots = hovered ? stored.id : nil
                let row = TranscriptMessageRow(message: stored, query: "", selectedHit: nil, seat: nil, reduceMotion: true, share: share(stored))
                    .frame(width: 520).padding(20).background(Color(nsColor: SilkwireTheme.windowNSColor))
                let (window, host) = mount(row.silkwireAppearance(), size: NSSize(width: 560, height: 190), appearance: appearance)
                let name = "\(theme.name)-row-\(hovered ? "hovered" : "resting")"
                let text = capture(host, name)
                taken.append(name)
                check(text.contains("Claude") && text.contains("slot") && !text.contains("fixture-claude-model") && !text.contains("Selected") && !text.contains("Ran:"),
                      "\(name): the name only, no model and no Selected/Ran line (read: \(text))")
                unmount(window)
            }
            TranscriptMessageRow.hoverForScreenshots = nil

            // The room window, and its sidebar.
            let roomSize = NSSize(width: 1500, height: 900)
            let (roomWindow, roomHost) = mount(ConversationView(store: store, notifications: CompletionNotifications()), size: roomSize, appearance: appearance)
            let roomText = capture(roomHost, "\(theme.name)-room")
            let sidebarText = capture(roomHost, "\(theme.name)-sidebar", crop: CGRect(x: 0, y: 0, width: 300, height: roomSize.height))
            taken += ["\(theme.name)-room", "\(theme.name)-sidebar"]
            check(sidebarText.contains("Agents") && sidebarText.contains("Claude") && sidebarText.contains("Hedy") && sidebarText.contains("Collaboration"),
                  "\(theme.name) sidebar: Agents (with Hedy) and the rooms are drawn (read: \(sidebarText))")
            check(!roomText.contains("fixture-claude-model") && !roomText.contains("fixture-codex-model"), "\(theme.name) room: no reply's model is drawn anywhere in the room")
            unmount(roomWindow)

            // Two Settings pages, and Hedy's page with her own picture.
            for (section, teammate, name, height) in [(AppSettingsSection.general, "all", "settings-general", 794.0), (.aboutYou, "all", "settings-aboutYou", 794.0), (.teammates, hedy.agent, "settings-hedy", 794.0)] {
                SettingsNavigation.shared.show(section, teammate: teammate)
                let size = NSSize(width: 1184, height: height)
                let (window, host) = mount(UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: size), size: size, appearance: appearance)
                let text = capture(host, "\(theme.name)-\(name)")
                taken.append("\(theme.name)-\(name)")
                switch section {
                case .general: check(text.contains("General") && text.contains("Completion"), "\(theme.name) General: the title, then the page (read: \(text.prefix(200)))")
                case .aboutYou: check(text.contains("About you") && text.contains("Robin"), "\(theme.name) About you: the title, then the page (read: \(text.prefix(200)))")
                default: check(text.contains("Hedy") && text.contains("Change avatar") && text.contains("Reset") && text.contains("Never sent"), "\(theme.name) Hedy: her page offers Change avatar… and Reset (read: \(text.prefix(240)))")
                }
                unmount(window)
            }
        }
        NSApplication.shared.appearance = nil
        try TeammateAvatarPictures.shared.reset(hedy.agent)
        try (taken.joined(separator: "\n") + "\n").write(to: shots.appendingPathComponent("pictures.txt"), atomically: true, encoding: .utf8)
        print("Pictures in \(shots.path): \(taken.count)")
        print("PolishFourShotsTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
