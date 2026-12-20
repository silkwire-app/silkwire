import AppKit
import SwiftUI
import Foundation

// Beta 17 polish, item 3: Ariadne has its own maximum width, 2400 points (it shared the reading
// drawers' 1500), still limited by the window.
// 1. Real mouse drags (leftMouseDown, leftMouseDragged…, leftMouseUp, posted at the handle and
//    delivered by the window's own hit testing) to Ariadne's widest and narrowest, in a large, an
//    ordinary and a small window, with the sidebar and the first room measured each time.
// 2. Relaunch: a second process of this test opens the same saved preferences.
// 3. A width saved before Beta 17 opens the same as it did, at every window width.
// 4. The other drawers keep their limits.
// No page is opened, so WebKit never starts: Ariadne shows its start page. The real window
// (ConversationView) is drawn offscreen with a synthetic library; nothing is sent anywhere.
// SILKWIRE_BETA17_ARIADNE_SHOTS=<folder> keeps the pictures.
// SILKWIRE_BETA17_ARIADNE_THEME=parchment|phosphor draws them in that theme (Midnight otherwise).

@MainActor private final class WidthTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-ariadne-width-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("This fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}
private final class WidthWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
@MainActor private func splitView(in view: NSView?) -> NSSplitView? {
    guard let view else { return nil }
    if let split = view as? NSSplitView, split.isVertical, split.subviews.count >= 2 { return split }
    for child in view.subviews { if let found = splitView(in: child) { return found } }
    return nil
}

@main struct Beta17AriadneWidthTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let files = FileManager.default, environment = ProcessInfo.processInfo.environment
        let relaunched = environment["SILKWIRE_B17_RELAUNCH"]
        let shots = environment["SILKWIRE_BETA17_ARIADNE_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try files.createDirectory(at: shots, withIntermediateDirectories: true) }
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("ariadne-width-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        // MARK: A disposable library with two rooms
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        UserIdentity.invalidate()
        var project = Project(); project.name = "Launch"; project.participants = ["claude", "codex"]; project.autoPlaceholder = false
        func room(_ title: String) -> Conversation {
            var c = Conversation(); c.projectID = project.id; c.title = title; c.roomMembers = ["claude", "codex"]; c.recipient = "team"
            c.messages = [Message(author: "Jason", text: "Where are we on the launch page?", state: "sent"),
                          Message(author: "Claude", text: "The copy is done and the pictures are in. I'd like one more look at the opening paragraph in a wide window before we call it finished.", state: "completed")]
            return c
        }
        let first = room("Launch page"), second = room("Pictures")
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.completionChime = false; preferences.grok.created = false
        var workspace = ConversationWorkspace(activeID: first.id, conversations: [first, second], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in WidthTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }

        // MARK: Preferences: this simulated Mac's, kept in a file so a second process finds them
        let defaults = SilkwireDefaults.store
        let widthKeys = [Ariadne.widthKey, WorkbenchLayout.widthKey, PanelWidths.futureKey, PanelWidths.alexandriaLibraryKey, PanelWidths.alexandriaPageKey, PanelWidths.folioKey]
        for key in widthKeys + ["room.width.v1", "silo.deck.v1", Ariadne.lastPageKey] { defaults.removeObject(forKey: key) }
        let theme = ThemeChoice(rawValue: ProcessInfo.processInfo.environment["SILKWIRE_BETA17_ARIADNE_THEME"] ?? "") ?? .midnight
        defaults.set(theme.rawValue, forKey: ThemeChoice.storageKey)
        NSApplication.shared.appearance = NSAppearance(named: theme == .parchment ? .aqua : .darkAqua)
        if let relaunched, let saved = NSDictionary(contentsOf: URL(fileURLWithPath: relaunched)) as? [String: Any] { for (key, value) in saved { defaults.set(value, forKey: key) } }
        AgentTestWorkbench.recording = true

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is WidthWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func settle(_ host: NSView) { for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.25) } }
        final class Mounted { let window: NSWindow, host: NSView, library: AlexandriaState; init(_ w: NSWindow, _ h: NSView, _ l: AlexandriaState) { window = w; host = h; library = l } }
        func mount(_ size: CGSize) throws -> Mounted {
            AlexandriaState.initialDrawer = nil
            AgentTestWorkbench.drawerFrames = [:]
            let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, theme == .parchment ? .light : .dark)))
            host.appearance = NSAppearance(named: theme == .parchment ? .aqua : .darkAqua)
            host.frame = NSRect(origin: .zero, size: size)
            let window = WidthWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = host.appearance
            window.contentView = host
            window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            settle(host)
            guard !NSApp.isActive, window.frame.maxX < 0 || window.frame.maxY < 0, let library = AgentTestWorkbench.library else { throw nativeFailure("window not mounted offscreen") }
            library.setDrawer(.ariadne, open: true); settle(host)
            return Mounted(window, host, library)
        }
        func unmount(_ m: Mounted) { m.library.setDrawer(.ariadne, open: false); settle(m.host); m.window.orderOut(nil); m.window.contentView = nil; m.window.close(); pump(0.3) }
        func drawer() -> CGRect { AgentTestWorkbench.drawerFrames["ariadne"] ?? .zero }
        func save(_ name: String, _ m: Mounted) {
            guard let shots, let rep = m.host.bitmapImageRepForCachingDisplay(in: m.host.bounds) else { return }
            m.host.cacheDisplay(in: m.host.bounds, to: rep)
            // Behind what the view draws: the window's own background, which shows through its clear parts.
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            m.host.effectiveAppearance.performAsCurrentDrawingAppearance { SilkwireTheme.windowNSColor.setFill(); m.host.bounds.fill(using: .destinationOver) }
            NSGraphicsContext.restoreGraphicsState()
            try? rep.representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent(name + ".png"))
        }
        func post(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat, _ m: Mounted) {
            let point = m.host.convert(NSPoint(x: x, y: m.host.isFlipped ? y : m.host.bounds.height - y), to: nil)
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: m.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { return }
            NSApp.postEvent(event, atStart: false)
            pump(0.05)
        }
        /// Presses Ariadne's handle halfway down its left edge, moves `distance` points (left is negative and widens) and lets go.
        func drag(_ distance: CGFloat, _ m: Mounted) {
            let frame = drawer(), x = frame.minX, y = frame.midY
            post(.leftMouseDown, x: x, y: y, m)
            for step in 1...8 { post(.leftMouseDragged, x: x + distance * CGFloat(step) / 8, y: y, m) }
            post(.leftMouseUp, x: x + distance, y: y, m)
            settle(m.host)
        }
        /// The sidebar's width, and how much of the space right of it Ariadne leaves clear for rooms.
        func measure(_ m: Mounted) -> (sidebar: CGFloat, clear: CGFloat) {
            let sidebar = splitView(in: m.host)?.arrangedSubviews.first?.frame.width ?? 0
            return (sidebar, drawer().minX - sidebar)
        }
        /// The first room's message field, in the window's top-left points.
        func composer(_ m: Mounted) -> CGRect? {
            guard let field = ComposerFocus.field(for: first.id, in: m.window) else { return nil }
            return field.convert(field.visibleRect, to: m.host)
        }
        func saved() -> Double { (defaults.object(forKey: Ariadne.widthKey) as? Double) ?? -1 }
        let wholeRoom = SiloLayout.defaultRoomWidth + SiloLayout.outerMargin * 2

        // MARK: 2. The second process
        if relaunched != nil {
            for (name, size) in [("large", CGSize(width: 3440, height: 1300)), ("small", CGSize(width: 1184, height: 820))] {
                let m = try mount(size)
                print("RELAUNCH \(name) width \(Int(drawer().width)) saved \(Int(saved()))")
                save("ariadne-\(name)-after-relaunch-from-\(saved() > 400 ? "widest" : "narrowest")", m)
                unmount(m)
            }
            return
        }
        func relaunch() throws -> [String: (Int, Int)] {
            let file = root.appendingPathComponent("preferences-" + UUID().uuidString + ".plist")
            let kept = Dictionary(uniqueKeysWithValues: widthKeys.compactMap { key in defaults.object(forKey: key).map { (key, $0) } })
            guard (kept as NSDictionary).write(to: file, atomically: true) else { throw nativeFailure("preferences not saved") }
            // The second process gets its own marked storage root, as every test process must.
            let temp = try NativeTemporaryDirectory.canonical(SilkwireTemporary.directory)
            var template = Array(temp.appendingPathComponent("Relaunch-XXXXXX").path.utf8CString)
            guard let made = mkdtemp(&template), let real = realpath(made, nil) else { throw nativeFailure("no root for the second process") }
            let home = URL(fileURLWithPath: String(cString: real), isDirectory: true), token = UUID().uuidString; free(real)
            defer { try? files.removeItem(at: home) }
            for folder in ["Home", "tmp"] { guard mkdir(home.appendingPathComponent(folder).path, 0o700) == 0 else { throw nativeFailure("Cannot prepare " + folder) } }
            let fd = open(home.appendingPathComponent(TestIsolation.markerName).path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600), bytes = Array(TestIsolation.marker(token: token).utf8)
            guard fd >= 0, write(fd, bytes, bytes.count) == bytes.count, close(fd) == 0 else { throw nativeFailure("Cannot mark the second process's root") }
            var childEnvironment = environment
            childEnvironment[TestIsolation.rootVariable] = home.path; childEnvironment[TestIsolation.tokenVariable] = token
            childEnvironment["HOME"] = home.appendingPathComponent("Home").path; childEnvironment["CFFIXED_USER_HOME"] = childEnvironment["HOME"]
            childEnvironment["TMPDIR"] = home.appendingPathComponent("tmp").path + "/"; childEnvironment["SILKWIRE_DEV_DATA"] = home.appendingPathComponent("Library").path
            childEnvironment["SILKWIRE_B17_RELAUNCH"] = file.path
            let child = Process(), pipe = Pipe()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
            child.environment = childEnvironment
            child.standardOutput = pipe; child.standardError = pipe
            try child.run()
            let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            child.waitUntilExit()
            var result: [String: (Int, Int)] = [:]
            for line in text.split(separator: "\n") where line.hasPrefix("RELAUNCH ") {
                print("    " + line)
                let part = line.split(separator: " "); result[String(part[1])] = (Int(part[3]) ?? 0, Int(part[5]) ?? 0)
            }
            if child.terminationStatus != 0 { print("    child exit \(child.terminationStatus): " + text.suffix(600)) }
            return result
        }

        // MARK: 1. Dragging
        var m = try mount(CGSize(width: 3440, height: 1300))
        var at = measure(m)
        print("    large, as first opened: Ariadne \(Int(drawer().width)), sidebar \(Int(at.sidebar)), clear \(Int(at.clear))")
        check(saved() == -1 && abs(drawer().width - 960) < 1, "a fresh library opens Ariadne at 960 pt and saves nothing (\(Int(drawer().width)))")
        save("ariadne-large-default", m)
        drag(-2600, m)
        at = measure(m)
        print("    large, widest: Ariadne \(Int(drawer().width)), sidebar \(Int(at.sidebar)), clear \(Int(at.clear)), saved \(Int(saved()))")
        check(abs(drawer().width - 2400) < 1 && abs(saved() - 2400) < 1, "3440 pt window: dragged as far left as it goes, Ariadne is 2400 pt and saves it (\(Int(drawer().width)), \(Int(saved())))")
        check(at.sidebar >= SidebarLayout.minimumWidth && at.clear >= wholeRoom, "3440 pt window, widest: the sidebar (\(Int(at.sidebar))) and one whole room (\(Int(at.clear)) of \(Int(wholeRoom))) stay clear")
        if let field = composer(m) {
            check(field.width > 300 && field.maxX <= drawer().minX, "3440 pt window, widest: the first room's typing box is all clear of Ariadne (ends \(Int(field.maxX)), Ariadne starts \(Int(drawer().minX)))")
        } else { check(false, "the first room's typing box was found") }
        save("ariadne-large-widest", m)
        unmount(m)
        var again = try relaunch()
        check(again["large"]?.0 == 2400 && again["large"]?.1 == 2400, "after relaunch Ariadne opens at 2400 pt (\(again["large"]?.0 ?? 0))")
        check((again["small"]?.0 ?? 9999) < 1184 - 236 && again["small"]?.1 == 2400, "after relaunch into a small window it fits that window (\(again["small"]?.0 ?? 0)) and keeps the saved 2400")

        m = try mount(CGSize(width: 3440, height: 1300))
        drag(2600, m)
        print("    large, narrowest: Ariadne \(Int(drawer().width)), saved \(Int(saved()))")
        check(abs(drawer().width - 380) < 1 && abs(saved() - 380) < 1, "3440 pt window: dragged as far right as it goes, Ariadne is 380 pt (\(Int(drawer().width)))")
        save("ariadne-large-narrowest", m)
        unmount(m)
        again = try relaunch()
        check(again["large"]?.0 == 380 && again["small"]?.0 == 380, "after relaunch it opens at 380 pt in both windows (\(again["large"]?.0 ?? 0), \(again["small"]?.0 ?? 0))")

        // A 2560 pt window has room for more than 1500 but not 2400: the window decides.
        defaults.removeObject(forKey: Ariadne.widthKey)
        m = try mount(CGSize(width: 2560, height: 1300))
        drag(-2600, m)
        at = measure(m)
        print("    2560, widest: Ariadne \(Int(drawer().width)), sidebar \(Int(at.sidebar)), clear \(Int(at.clear)), saved \(Int(saved()))")
        check(drawer().width > 1500 && at.clear >= wholeRoom - 1, "2560 pt window, widest: wider than 1500 (\(Int(drawer().width))) with one whole room clear (\(Int(at.clear)))")
        save("ariadne-2560-widest", m)
        unmount(m)

        defaults.removeObject(forKey: Ariadne.widthKey)
        m = try mount(CGSize(width: 1184, height: 820))
        let smallDefault = drawer().width
        drag(-900, m)
        at = measure(m)
        print("    small, opened \(Int(smallDefault)); widest: Ariadne \(Int(drawer().width)), sidebar \(Int(at.sidebar)), clear \(Int(at.clear)), saved \(Int(saved()))")
        let smallDetail = 1184 - at.sidebar
        check(abs(drawer().width - PanelDrawer.width(detailWidth: smallDetail, wanted: 1500)) < 2, "1184 pt window, widest: the same \(Int(drawer().width)) pt every drawer's window rule gives, as in Beta 16")
        check(at.sidebar >= SidebarLayout.minimumWidth && at.clear >= WorkbenchLayout.roomPeek - 1, "1184 pt window, widest: the sidebar is whole and a strip of the room shows (\(Int(at.clear)))")
        save("ariadne-small-widest", m)
        drag(1200, m)
        print("    small, narrowest: Ariadne \(Int(drawer().width)), clear \(Int(measure(m).clear))")
        check(abs(drawer().width - 380) < 1, "1184 pt window: dragged right, Ariadne is 380 pt (\(Int(drawer().width)))")
        save("ariadne-small-narrowest", m)
        unmount(m)

        // MARK: 3. Widths saved before Beta 17 (380 to 1500), and the default, open exactly as they did
        var changed: [String] = []
        for detail in stride(from: CGFloat(500), through: 4000, by: 10) {
            for saved in stride(from: CGFloat(380), through: 1500, by: 40) where abs(Ariadne.width(detailWidth: detail, preferred: saved) - PanelDrawer.width(detailWidth: detail, wanted: saved)) > 0.001 { changed.append("\(Int(saved)) in \(Int(detail))") }
        }
        check(changed.isEmpty, "every width saved before Beta 17 opens as it did, in every window (\(changed.prefix(3)))")
        var narrower = 0, jumps = 0, crowded = 0
        for detail in stride(from: CGFloat(500), through: 4000, by: 10) {
            var last: CGFloat = 0
            for wanted in stride(from: CGFloat(380), through: 2400, by: 10) {
                let width = Ariadne.width(detailWidth: detail, preferred: wanted)
                if width < last { narrower += 1 }
                if width - last > 10.001, last > 0 { jumps += 1 }
                if width > 1500, detail - WorkbenchLayout.railWidth - PanelDrawer.edgeGap - width < wholeRoom - 0.001 { crowded += 1 }
                last = width
            }
        }
        check(narrower == 0 && jumps == 0, "dragging left never narrows Ariadne or makes it jump, in every window")
        check(crowded == 0, "past 1500 pt one whole room always stays clear, in every window")
        check(Ariadne.defaultWidth == 960 && Ariadne.maximumWidth == 2400 && Ariadne.width(detailWidth: 5000, preferred: 9999) == 2400 && Ariadne.width(detailWidth: 5000, preferred: .nan) == 960, "limits: default 960, maximum 2400, an unreadable saved width opens at 960")

        // MARK: 4. The other drawers
        check(SiloLayout.maximumReaderWidth == 1500 && SiloLayout.minimumReaderWidth == 560 && SiloLayout.defaultReaderWidth == 1060 && WorkbenchLayout.maximumPanelWidth == 1100 && WorkbenchLayout.defaultPanelWidth == 600 && PanelWidths.folioDefault == 490,
              "the other drawers' limits are Beta 16's (reading 560–1500, Future and Forge up to 1100)")
        check(PanelDrawer.alexandriaWidth(detailWidth: 5000, preferred: 9999) == 1500 && PanelDrawer.workbenchWidth(detailWidth: 5000, preferred: 9999) == 1100, "in a huge window Alexandria still stops at 1500 and Future and Forge at 1100")
        check(widthKeys.dropFirst().allSatisfy { key in [PanelWidths.futureKey, PanelWidths.alexandriaLibraryKey, PanelWidths.alexandriaPageKey].contains(key) || defaults.object(forKey: key) == nil }, "dragging Ariadne saved no other drawer's width")

        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { print("SUITE FAIL: Beta17AriadneWidthTests"); exit(1) }
        print("SUITE PASS: Beta17AriadneWidthTests")
    }
}
