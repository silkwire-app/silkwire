import AppKit
import SwiftUI
import Foundation

// Pictures for next-build-1 (Dec 11): the real window (ConversationView) offscreen, in Midnight and
// Parchment, with a throwaway library: the sidebar, Forge, Ariadne's panel and start page, and the
// questions with their two buttons, above the composer and in the strip over the screen.
// SILKWIRE_NEXT_BUILD_SHOTS=<folder> receives the PNGs. No provider or server is contacted: both
// questions are left unanswered, and the steps never run.

@MainActor private final class ShotsScreen: ComputerDriving {
    var backendName = "synthetic", lastSyntheticEvent = Date.distantPast
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget() }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { ComputerScreenshot(png: Data(), frame: .zero, scale: 1, backend: "synthetic") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { [:] }
}

@MainActor private final class Shots3Transport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-next-build-shots-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Shots fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class Shots3Window: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct NextBuildShotsTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        guard let shots = ProcessInfo.processInfo.environment["SILKWIRE_NEXT_BUILD_SHOTS"] else { print("Set SILKWIRE_NEXT_BUILD_SHOTS"); exit(2) }
        let files = FileManager.default
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("NextBuildShots-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        var project = Project(); project.name = "Corner Shop"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"
        for (index, line) in [("Jason", "Can someone tidy the old test folder and restart the test site?"), ("Claude", "On it. I'll clear the old test folder first."), ("Codex", "I'll restart the test site once that's done.")].enumerated() {
            team.messages.append(Message(author: line.0, text: line.1, state: line.0 == "Jason" ? "sent" : "completed", createdAt: Date(timeIntervalSinceNow: Double(index - 10) * 60)))
        }
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root), key = root.appendingPathComponent("agents-key").path
        let center = ComputerControlCenter(root: root.appendingPathComponent("Computer Control"), driver: ShotsScreen(), live: false, initialIdle: 3600, keyCreator: { _ in AgentSSHKey(privateKeyPath: key, publicKey: "ssh-ed25519 SYNTHETIC", fingerprint: "SYNTHETIC", createdAt: Date()) })
        center.createAgentKey()
        let store = ConversationStore(directory: root, transportFactory: { _, _ in Shots3Transport() }, environment: env, workspaceSandbox: env, computer: center, sqlite: false)
        defer { store.shutdown() }
        let defaults = SilkwireDefaults.store
        defaults.set(SiloNavigator.encode(.init(openIDs: [team.id], focusedID: team.id)), forKey: "silo.deck.v1")
        defaults.set(640.0, forKey: "room.width.v1")
        _ = try FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project.id).update { board in
            for (id, title, status) in [("F000001", "Opening hours on the front page", FeatureStatus.building), ("F000002", "A bigger phone number", .review), ("F000003", "Holiday notice", .ready)] {
                board.record(FeatureItem(id: id, title: title, description: "What to build: " + title + ".", acceptanceCriteria: ["Works on a phone"], status: status, owner: "claude", priority: .normal, originRoomID: team.id),
                             replacing: nil, actor: "Jason", roomID: team.id, reason: "Created the card", at: Date(timeIntervalSinceNow: -7200))
            }
            board.nextID = 4
        }
        WorkbenchPresenter.shared.refresh(store)
        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is Shots3Window { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        pump(0.5)
        func ask(_ agent: String, _ command: String) throws {
            let request = try ComputerRequest.validate(["action": "shell", "command": command])
            Task { @MainActor in _ = await center.perform(request, agent: agent, conversationID: team.id.uuidString.lowercased(), requestID: "shots-" + agent, projectRoots: [], progress: { _ in }) }
            pump(0.3)
        }
        var count = 0
        func shoot(_ name: String, _ view: AnyView, _ size: NSSize, dark: Bool) throws {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let host = NSHostingView(rootView: AnyView(view.background(SilkwireTheme.canvas).environment(\.colorScheme, dark ? .dark : .light)))
            host.sizingOptions = []; host.appearance = appearance; host.frame = NSRect(origin: .zero, size: size)
            let window = Shots3Window(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = appearance
            window.contentView = host; window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            for _ in 0..<5 { host.layoutSubtreeIfNeeded(); pump(0.3) }
            guard !NSApplication.shared.isActive, window.frame.maxX < 0 || window.frame.maxY < 0 else { throw nativeFailure("Shots window must stay off screen") }
            if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try files.createDirectory(atPath: shots, withIntermediateDirectories: true)
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: shots).appendingPathComponent((dark ? "midnight-" : "parchment-") + name + ".png")); count += 1
            }
            window.orderOut(nil); window.contentView = nil; window.close(); pump(0.2)
        }
        let size = NSSize(width: 1320, height: 820)
        func eachTheme(_ draw: (Bool) throws -> Void) throws {
            for dark in [true, false] {
                defaults.set((dark ? ThemeChoice.midnight : .parchment).rawValue, forKey: ThemeChoice.storageKey)
                NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                try draw(dark)
            }
        }
        func main() -> AnyView { AnyView(ConversationView(store: store, notifications: CompletionNotifications())) }
        try eachTheme { dark in
            AlexandriaState.initialDrawer = .workbench; WorkbenchPresenter.shared.openCard = nil
            try shoot("sidebar-and-forge", main(), size, dark: dark)
            WorkbenchPresenter.shared.openCard = "F000001"
            try shoot("forge-card", main(), size, dark: dark)
            WorkbenchPresenter.shared.openCard = nil
            AlexandriaState.initialDrawer = .ariadne
            try shoot("ariadne-panel-and-start-page", main(), size, dark: dark)
        }
        AlexandriaState.initialDrawer = nil
        let restart = "ssh -i '" + key + "' eve@shop.invalid systemctl restart shop-staging"
        try ask("claude", "rm -rf ~/Documents/old-tests")
        guard center.pending.count == 1, center.pending[0].always == nil else { throw nativeFailure("the two-button question isn't waiting") }
        try eachTheme { try shoot("question-two-buttons", main(), size, dark: $0) }
        try ask("codex", restart)
        guard center.pending.count == 2, center.pending.allSatisfy({ $0.always == nil }) else { throw nativeFailure("both questions should wait with two buttons") }
        try eachTheme { dark in
            try shoot("questions-both", main(), size, dark: dark)
            try shoot("strip-over-the-screen", AnyView(DriveBannerView(center: center).padding(20)), NSSize(width: 820, height: 330), dark: dark)
        }
        center.stopTasks(conversationID: team.id.uuidString.lowercased())
        NSApplication.shared.appearance = nil
        print("\(count) pictures written to \(shots)")
        exit(count == 12 ? 0 : 1)
    }
}
