import AppKit
import SwiftUI

// Beta 16, part B, item 7b: with Settings › Appearance open, clicking Midnight, Phosphor or
// Parchment repaints Settings and the room at once, while Appearance stays open.
// Each choice is a real mouse click (leftMouseDown, leftMouseUp) posted to the Settings window on
// that segment of the picker; nothing sets the choice directly. Both windows are checked by their
// pixels after each click. Synthetic library; every window stays offscreen; the real Mac's
// appearance is never read or changed.
// SILKWIRE_BETA16_SHOTS=<folder> keeps the pictures.

private final class RepaintWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor private final class RepaintTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-repaint"); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {}
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic, no providers") }
}

@main struct AppearancePickerRepaintTests {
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
        let root = temp.appendingPathComponent("PickerRepaint-" + UUID().uuidString)
        let library = root.appendingPathComponent("Library")
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_BETA16_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try files.createDirectory(at: shots, withIntermediateDirectories: true) }

        let defaults = SilkwireDefaults.store
        let savedTheme = defaults.object(forKey: ThemeChoice.storageKey)
        defer { defaults.set(savedTheme, forKey: ThemeChoice.storageKey); NSApp.appearance = nil }
        // A light Mac, nothing chosen: the room starts in Parchment.
        defaults.set("Light", forKey: "AppleInterfaceStyle")
        defaults.removeObject(forKey: ThemeChoice.storageKey)
        AppearanceFollow.shared.applySaved()

        AgentBriefing.folderOverride = library.appendingPathComponent("About You"); try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder)
        SetupModel.folderOverride = library.appendingPathComponent("Setup")
        var project = Project(); project.name = "Observatory"; project.participants = ["claude"]; project.autoPlaceholder = false
        var room = Conversation(); room.projectID = project.id; room.title = "Collaboration"
        room.messages = [Message(author: "Jason", text: "A note so the room is on screen.", state: "sent")]
        room.draft = "Unsent draft"
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.completionChime = false; preferences.grok.created = false
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: library)
        let store = ConversationStore(directory: library, transportFactory: { _, _ in RepaintTransport() }, environment: environment, workspaceSandbox: environment, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("Synthetic library failed to load") }
        try SetupModel.persist(SetupState(completed: true)); SetupModel.shared.reload()

        func pump(_ seconds: TimeInterval = 0.3) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is RepaintWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func dominant(_ view: NSView, _ rect: CGRect, keep name: String? = nil) -> NSColor? {
            view.layoutSubtreeIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
            view.cacheDisplay(in: view.bounds, to: rep)
            if let shots, let name { try? rep.representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent(name + ".png")) }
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
        func hex(_ c: NSColor?) -> String {
            guard let c else { return "none" }
            return String(format: "#%02x%02x%02x", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
        }
        func near(_ c: NSColor?, _ target: ThemeRGB, _ slack: Double = 6) -> Bool {
            guard let c else { return false }
            return abs(c.redComponent - target.red) * 255 <= slack && abs(c.greenComponent - target.green) * 255 <= slack && abs(c.blueComponent - target.blue) * 255 <= slack
        }

        // The room.
        let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).frame(width: 1100, height: 720)))
        host.frame = NSRect(x: 0, y: 0, width: 1100, height: 720)
        let window = RepaintWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.title = "Silkwire"; window.contentView = host
        window.orderFront(nil)
        pump(0.6)
        guard !NSApp.isActive, window.frame.maxX < 0 || window.frame.maxY < 0 else { throw nativeFailure("Room window left the offscreen area") }
        defer { window.orderOut(nil); window.contentView = nil; window.close() }

        // Settings, open on Appearance.
        SettingsNavigation.shared.show(.appearance)
        let settingsHost = NSHostingView(rootView: UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: NSSize(width: 980, height: 640)).silkwireAppearance())
        settingsHost.frame = NSRect(x: 0, y: 0, width: 980, height: 640)
        let settings = RepaintWindow(contentRect: settingsHost.bounds, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        settings.isReleasedWhenClosed = false; settings.title = "Settings"; settings.contentView = settingsHost
        settings.orderFront(nil)
        pump(0.6)
        guard settings.frame.maxX < 0 || settings.frame.maxY < 0 else { throw nativeFailure("Settings left the offscreen area") }
        defer { settings.orderOut(nil); settings.contentView = nil; settings.close() }
        func picker(_ view: NSView) -> NSSegmentedControl? {
            if let picker = view as? NSSegmentedControl, picker.segmentCount == ThemeChoice.allCases.count { return picker }
            return view.subviews.lazy.compactMap { picker($0) }.first
        }
        guard let segments = picker(settingsHost) else { throw nativeFailure("The theme picker isn't in Settings › Appearance") }
        let start = (room: dominant(host, CGRect(x: 16, y: 160, width: 180, height: 220)), settings: dominant(settingsHost, CGRect(x: 15, y: 120, width: 185, height: 290)))
        check(near(start.room, ThemePalette.parchment.sidebar, 8), "before any click, the room is Parchment (\(hex(start.room)))")

        /// A real click on one segment, at its middle, in the Settings window.
        func clickSegment(_ choice: ThemeChoice) {
            guard let index = ThemeChoice.allCases.firstIndex(of: choice) else { return }
            var x: CGFloat = 0
            for segment in 0..<index { x += segments.width(forSegment: segment) > 0 ? segments.width(forSegment: segment) : segments.bounds.width / CGFloat(segments.segmentCount) }
            let width = segments.width(forSegment: index) > 0 ? segments.width(forSegment: index) : segments.bounds.width / CGFloat(segments.segmentCount)
            let local = NSPoint(x: x + width / 2, y: segments.bounds.midY)
            let point = segments.convert(local, to: nil)
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: settings.windowNumber,
                                                  context: nil, eventNumber: 0, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0) { NSApp.postEvent(event, atStart: false) }
            }
            pump(0.6)
        }
        guard let composer = ComposerFocus.field(for: store.conversation.id, in: window) else { throw nativeFailure("The room's composer isn't on screen") }
        let draft = composer.string

        /// What a room and Settings look like when they open in a theme: fresh windows, made after
        /// the choice was saved, are the reference for the windows that were already open.
        func fresh() -> (room: NSColor?, card: NSColor?, settings: NSColor?) {
            let roomHost = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).frame(width: 1100, height: 720)))
            roomHost.frame = host.frame
            let roomWindow = RepaintWindow(contentRect: roomHost.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            roomWindow.isReleasedWhenClosed = false; roomWindow.contentView = roomHost; roomWindow.orderFront(nil)
            let settingsCopy = NSHostingView(rootView: UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: NSSize(width: 980, height: 640)).silkwireAppearance())
            settingsCopy.frame = settingsHost.frame
            let settingsWindow = RepaintWindow(contentRect: settingsCopy.bounds, styleMask: [.titled, .closable], backing: .buffered, defer: false)
            settingsWindow.isReleasedWhenClosed = false; settingsWindow.contentView = settingsCopy; settingsWindow.orderFront(nil)
            pump(0.6)
            let colors = (dominant(roomHost, CGRect(x: 16, y: 160, width: 180, height: 220)), dominant(roomHost, CGRect(x: 420, y: 200, width: 360, height: 260)),
                          dominant(settingsCopy, CGRect(x: 15, y: 120, width: 185, height: 290)))
            for window in [roomWindow, settingsWindow] { window.orderOut(nil); window.contentView = nil; window.close() }
            pump(0.2)
            return colors
        }
        func same(_ a: NSColor?, _ b: NSColor?) -> Bool {
            guard let a, let b else { return false }
            return abs(a.redComponent - b.redComponent) * 255 <= 3 && abs(a.greenComponent - b.greenComponent) * 255 <= 3 && abs(a.blueComponent - b.blueComponent) * 255 <= 3
        }
        var previous = (room: start.room, card: dominant(host, CGRect(x: 420, y: 200, width: 360, height: 260)), settings: start.settings)
        for choice in [ThemeChoice.midnight, .phosphor, .parchment] {
            clickSegment(choice)
            check(defaults.string(forKey: ThemeChoice.storageKey) == choice.rawValue && AppearanceFollow.shared.choice == choice,
                  "a click on \(choice.title) saves and applies it (\(defaults.string(forKey: ThemeChoice.storageKey) ?? "nothing"))")
            let roomSide = dominant(host, CGRect(x: 16, y: 160, width: 180, height: 220), keep: "picker-room-" + choice.rawValue)
            let roomCard = dominant(host, CGRect(x: 420, y: 200, width: 360, height: 260))
            let settingsSide = dominant(settingsHost, CGRect(x: 15, y: 120, width: 185, height: 290), keep: "picker-settings-" + choice.rawValue)
            let expected = fresh()
            check(!same(roomSide, previous.room) && same(roomSide, expected.room),
                  "\(choice.title): the open room's sidebar repaints at once, to what a room opened in \(choice.title) shows (\(hex(previous.room)) → \(hex(roomSide)), fresh \(hex(expected.room)))")
            check(!same(roomCard, previous.card) && same(roomCard, expected.card),
                  "\(choice.title): the open room repaints at once (\(hex(previous.card)) → \(hex(roomCard)), fresh \(hex(expected.card)))")
            check(!same(settingsSide, previous.settings) && same(settingsSide, expected.settings),
                  "\(choice.title): the open Settings repaints at once (\(hex(previous.settings)) → \(hex(settingsSide)), fresh \(hex(expected.settings)))")
            previous = (roomSide, roomCard, settingsSide)
            check(settings.isVisible && SettingsNavigation.shared.section == .appearance && picker(settingsHost) === segments,
                  "\(choice.title): Settings stays open on Appearance, the same picker")
            check(segments.selectedSegment == ThemeChoice.allCases.firstIndex(of: choice), "\(choice.title): the picker shows \(choice.title) picked")
            check(ComposerFocus.field(for: store.conversation.id, in: window) === composer && composer.string == draft, "\(choice.title): the room keeps its composer and unsent draft")
        }

        print("AppearancePickerRepaintTests: \(checks) checks, \(failures) failures")
        if failures > 0 { print("SUITE FAIL: AppearancePickerRepaintTests"); exit(1) }
        print("SUITE PASS: AppearancePickerRepaintTests")
    }
}
