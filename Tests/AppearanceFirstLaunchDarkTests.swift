import AppKit
import SwiftUI

// Beta 16, part B, item 7a: the first launch of a fresh library, with macOS already Dark and
// Match my Mac (nothing saved), opens in Midnight.
// A fresh, disposable library (a diagnostic run) keeps Silkwire's preferences in memory, and that
// store never holds the Mac's own AppleInterfaceStyle. Here the Mac's setting is put where macOS
// keeps it for the app, the argument domain (volatile, never written to disk), and Silkwire's own
// store is left without one, as on that first launch. Every window stays offscreen; nothing reads
// or changes the real Mac's appearance or any real library.
// SILKWIRE_BETA16_SHOTS=<folder> keeps the pictures.

private final class FirstLaunchWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor private final class FirstLaunchTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-first-launch"); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {}
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic, no providers") }
}

@main struct AppearanceFirstLaunchDarkTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ label: String) {
            checks += 1
            if ok { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let files = FileManager.default
        guard let tmp = ProcessInfo.processInfo.environment["TMPDIR"] else { throw nativeFailure("Run through Scripts/test.swift") }
        let temp = try NativeTemporaryDirectory.canonical(URL(fileURLWithPath: tmp))
        guard temp.path.hasPrefix("/private/tmp/") || temp.path.hasPrefix("/private/var/folders/") else { throw nativeFailure("Synthetic temp folder only") }
        let root = temp.appendingPathComponent("FirstLaunchDark-" + UUID().uuidString)
        let library = root.appendingPathComponent("Library")
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_BETA16_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try files.createDirectory(at: shots, withIntermediateDirectories: true) }

        // The Mac: Dark, where macOS answers it (the argument domain stands in for the global one).
        let defaults = SilkwireDefaults.store
        func setMac(_ style: String?) {
            var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            arguments["AppleInterfaceStyle"] = style
            UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        }
        defer { setMac(nil); NSApp.appearance = nil }
        // A fresh library: no appearance chosen, and Silkwire's own store knows nothing of the Mac.
        defaults.removeObject(forKey: ThemeChoice.storageKey)
        defaults.removeObject(forKey: "AppleInterfaceStyle")
        setMac("Dark")
        check(defaults is IsolatedDefaults && defaults.object(forKey: "AppleInterfaceStyle") == nil,
              "Silkwire's own preferences are the private in-memory store and hold no Mac appearance, as on a disposable library's first launch")
        check(defaults.object(forKey: ThemeChoice.storageKey) == nil, "a fresh library has no appearance saved: Match my Mac")

        // First launch: what the app does before its first window draws.
        AppearanceFollow.shared.applySaved()
        check(AppearanceFollow.shared.choice == .system, "the choice is Match my Mac")
        check(ThemeChoice.macIsDark, "Silkwire sees the Mac is Dark")
        check(NSApp.appearance?.name == .darkAqua, "the app is Midnight's dark appearance before any window opens (\(NSApp.appearance?.name.rawValue ?? "none"))")
        check(AppearanceFollow.shared.darkChoice == .midnight && AppearanceFollow.shared.choice.palette(systemIsDark: ThemeChoice.macIsDark).name == ThemePalette.midnight.name,
              "Match my Mac on a dark Mac is Midnight")

        // The first window a fresh library shows is setup; then the room.
        var project = Project(); project.name = "Observatory"; project.autoPlaceholder = true
        var room = Conversation(); room.projectID = project.id; room.title = "Team conversation"
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.completionChime = false
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: library)
        let store = ConversationStore(directory: library, transportFactory: { _, _ in FirstLaunchTransport() }, environment: environment, workspaceSandbox: environment, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("Synthetic library failed to load") }
        AgentBriefing.folderOverride = library.appendingPathComponent("About You")
        SetupModel.folderOverride = library.appendingPathComponent("Setup")
        try SetupModel.persist(SetupState()); SetupModel.shared.reload()

        func pump(_ seconds: TimeInterval = 0.3) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is FirstLaunchWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        /// The most common color in a rectangle of the window's content (points, top-left origin).
        func dominant(_ view: NSView, _ rect: CGRect, keep name: String) -> NSColor? {
            view.layoutSubtreeIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
            view.cacheDisplay(in: view.bounds, to: rep)
            if let shots { try? rep.representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent(name + ".png")) }
            let scale = CGFloat(rep.pixelsWide) / view.bounds.width
            var counts: [String: (Int, NSColor)] = [:]
            for y in stride(from: Int(rect.minY * scale), to: Int(rect.maxY * scale), by: 3) {
                for x in stride(from: Int(rect.minX * scale), to: Int(rect.maxX * scale), by: 3) {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    let key = String(format: "%02x%02x%02x", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
                    counts[key] = ((counts[key]?.0 ?? 0) + 1, c)
                }
            }
            return counts.values.max { $0.0 < $1.0 }?.1
        }
        func luminance(_ c: NSColor?) -> Double {
            guard let c else { return -1 }
            return 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
        }
        func hex(_ c: NSColor?) -> String {
            guard let c else { return "none" }
            return String(format: "#%02x%02x%02x", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
        }
        func near(_ c: NSColor?, _ target: ThemeRGB, _ slack: Double = 6) -> Bool {
            guard let c else { return false }
            return abs(c.redComponent - target.red) * 255 <= slack && abs(c.greenComponent - target.green) * 255 <= slack && abs(c.blueComponent - target.blue) * 255 <= slack
        }

        // Setup, the first window.
        let setupHost = NSHostingView(rootView: OnboardingView(store: store, setup: SetupModel.shared).silkwireAppearance())
        setupHost.frame = NSRect(x: 0, y: 0, width: 960, height: 640)
        let setupWindow = FirstLaunchWindow(contentRect: setupHost.bounds, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        setupWindow.isReleasedWhenClosed = false; setupWindow.title = "Set Up Silkwire"
        setupWindow.contentView = setupHost
        setupHost.layoutSubtreeIfNeeded()
        check(setupWindow.appearance?.name == .darkAqua, "setup's window is dark from its first layout")
        setupWindow.orderFront(nil)
        pump(0.8)
        guard !NSApp.isActive, setupWindow.frame.maxX < 0 || setupWindow.frame.maxY < 0 else { throw nativeFailure("Setup window left the offscreen area") }
        let setupPage = dominant(setupHost, CGRect(x: 300, y: 200, width: 400, height: 300), keep: "first-launch-dark-setup")
        check(luminance(setupPage) < 0.2, "setup opens dark on a dark Mac (\(hex(setupPage)))")
        setupWindow.orderOut(nil); setupWindow.contentView = nil; setupWindow.close()

        // The room.
        try SetupModel.persist(SetupState(completed: true)); SetupModel.shared.reload()
        let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).frame(width: 1100, height: 720)))
        host.frame = NSRect(x: 0, y: 0, width: 1100, height: 720)
        let window = FirstLaunchWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.title = "Silkwire"
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        check(window.appearance?.name == .darkAqua, "the room window is dark from its first layout")
        window.orderFront(nil)
        pump(0.8)
        let sidebar = dominant(host, CGRect(x: 16, y: 160, width: 180, height: 220), keep: "first-launch-dark-room")
        let roomArea = dominant(host, CGRect(x: 420, y: 200, width: 360, height: 260), keep: "first-launch-dark-room")
        check(near(sidebar, ThemePalette.midnight.sidebar, 8), "the sidebar is Midnight's (\(hex(sidebar)))")
        check(luminance(roomArea) < 0.2, "the room is dark (\(hex(roomArea)))")
        check(defaults.object(forKey: ThemeChoice.storageKey) == nil, "following the Mac saves no choice")

        // Settings › Appearance shows Match my Mac picked.
        SettingsNavigation.shared.show(.appearance)
        let settingsHost = NSHostingView(rootView: UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: NSSize(width: 980, height: 640)).silkwireAppearance())
        settingsHost.frame = NSRect(x: 0, y: 0, width: 980, height: 640)
        let settings = FirstLaunchWindow(contentRect: settingsHost.bounds, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        settings.isReleasedWhenClosed = false; settings.contentView = settingsHost
        settings.orderFront(nil)
        pump(0.6)
        func picker(_ view: NSView) -> NSSegmentedControl? {
            if let picker = view as? NSSegmentedControl, picker.segmentCount == ThemeChoice.allCases.count { return picker }
            return view.subviews.lazy.compactMap { picker($0) }.first
        }
        let segments = picker(settingsHost)
        check(segments?.selectedSegment == ThemeChoice.allCases.firstIndex(of: .system), "Settings › Appearance shows Match my Mac picked")
        let settingsSide = dominant(settingsHost, CGRect(x: 15, y: 120, width: 185, height: 290), keep: "first-launch-dark-settings")
        check(luminance(settingsSide) < 0.2, "Settings is dark too (\(hex(settingsSide)))")
        settings.orderOut(nil); settings.contentView = nil; settings.close()

        // The same first launch on a light Mac is Parchment (it really follows the Mac).
        setMac(nil)
        AppearanceFollow.shared.applySaved()
        pump(0.5)
        check(!ThemeChoice.macIsDark && NSApp.appearance?.name == .aqua && window.appearance?.name == .aqua, "on a light Mac the same first launch is Parchment")
        let lightSidebar = dominant(host, CGRect(x: 16, y: 160, width: 180, height: 220), keep: "first-launch-light-room")
        check(luminance(lightSidebar) > 0.45, "and the sidebar is light (\(hex(lightSidebar)))")
        window.orderOut(nil); window.contentView = nil; window.close()

        print("AppearanceFirstLaunchDarkTests: \(checks) checks, \(failures) failures")
        if failures > 0 { print("SUITE FAIL: AppearanceFirstLaunchDarkTests"); exit(1) }
        print("SUITE PASS: AppearanceFirstLaunchDarkTests")
    }
}
