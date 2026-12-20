import AppKit
import SwiftUI

// Appearance follows the Mac (Jason, Nov 29). Synthetic library only. Nothing here reads
// Jason's Staging library or changes his Mac's appearance: the Mac is simulated in
// the isolated defaults store, and every window stays off screen.
//
// SILKWIRE_APPEARANCE_SHOTS=<folder> keeps the PNGs (title bar included). Without it the
// pictures are checked and discarded.

private final class AppearanceShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor private final class QuietTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-appearance")
        identity = value
        return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {}
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic appearance check, no providers") }
}

@main struct AppearanceFollowTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["NSTextInsertionPointBlinkPeriodOn"] = 1_000_000
        arguments["NSTextInsertionPointBlinkPeriodOff"] = 0
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        let defaults = SilkwireDefaults.store
        let savedTheme = defaults.object(forKey: ThemeChoice.storageKey)
        defer {
            defaults.set(savedTheme, forKey: ThemeChoice.storageKey)
            NSApp.appearance = nil
        }
        func setMac(dark: Bool) {
            defaults.set(dark ? "Dark" : "Light", forKey: "AppleInterfaceStyle")
        }
        defaults.removeObject(forKey: ThemeChoice.storageKey)
        setMac(dark: false)
        let before = defaults.object(forKey: ThemeChoice.storageKey)
        AppearanceFollow.shared.applySaved()
        check(before == nil && defaults.object(forKey: ThemeChoice.storageKey) == nil, "a fresh library saves no appearance choice")
        check(AppearanceFollow.shared.choice == .system && NSApp.appearance?.name == .aqua, "with nothing saved, a light Mac is Parchment's appearance before any window")
        check(ThemeChoice.decode(nil) == .system && ThemeChoice.decode("midnight") == .midnight && ThemeChoice.decode("parchment") == .parchment, "nothing saved follows the Mac; a saved Midnight or Parchment stays")

        defaults.set("nonsense", forKey: ThemeChoice.storageKey)
        setMac(dark: false)
        AppearanceFollow.shared.applySaved()
        check(defaults.string(forKey: ThemeChoice.storageKey) == "nonsense" && NSApp.appearance?.name == .darkAqua, "an unknown saved value stays Midnight and is not rewritten")
        defaults.removeObject(forKey: ThemeChoice.storageKey)

        let files = FileManager.default
        guard let tmp = ProcessInfo.processInfo.environment["TMPDIR"], let dev = ProcessInfo.processInfo.environment["SILKWIRE_DEV_DATA"] else {
            throw nativeFailure("Run through Scripts/test.swift with its synthetic fixture root")
        }
        // development-library is not created yet, so resolve its parent. realpath of the
        // missing leaf itself does not come back as a path under the fixture root.
        let temp = try NativeTemporaryDirectory.canonical(URL(fileURLWithPath: tmp))
        let devRoot = try NativeTemporaryDirectory.canonical(URL(fileURLWithPath: dev).deletingLastPathComponent())
        guard temp.path.hasPrefix("/private/tmp/") || temp.path.hasPrefix("/private/var/folders/"),
              devRoot.path == temp.deletingLastPathComponent().path && temp.lastPathComponent == "tmp" else { throw nativeFailure("Fixture paths must be synthetic (temp \(temp.path), dev \(dev))") }
        let root = temp.appendingPathComponent("AppearanceFollow-" + UUID().uuidString)
        let library = root.appendingPathComponent("Library")
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let keep = ProcessInfo.processInfo.environment["SILKWIRE_APPEARANCE_SHOTS"]
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? files.temporaryDirectory.appendingPathComponent("appearance-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? files.removeItem(at: shots) } }

        AgentBriefing.folderOverride = library.appendingPathComponent("About You")
        try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder)
        SetupModel.folderOverride = library.appendingPathComponent("Setup")
        var project = Project()
        project.name = "Observatory"
        project.participants = ["claude"]
        project.autoPlaceholder = false
        var room = Conversation()
        room.projectID = project.id
        room.title = "Collaboration"
        room.messages = [Message(author: "Jason", text: "A short note so the room is on screen.", state: "sent")]
        room.draft = "Unsent draft"
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true
        preferences.completionChime = false
        preferences.grok.created = false
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: library)
        let store = ConversationStore(directory: library, transportFactory: { _, _ in QuietTransport() }, environment: environment, workspaceSandbox: environment, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("Synthetic library failed to load: \(store.storageError ?? "")") }
        try SetupModel.persist(SetupState(completed: true))
        SetupModel.shared.reload()

        func pump(_ seconds: TimeInterval = 0.2) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is AppearanceShotWindow {
                    window.contentView?.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                }
            }
        }
        struct Picture { let width: Int; let height: Int; let pixels: [UInt32]; let scale: CGFloat }
        func capture(_ window: NSWindow, _ name: String) throws -> Picture {
            guard let frame = window.contentView?.superview else { throw nativeFailure("No window frame for \(name)") }
            frame.layoutSubtreeIfNeeded(); frame.display()
            guard let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { throw nativeFailure("No bitmap for \(name)") }
            frame.cacheDisplay(in: frame.bounds, to: bitmap)
            guard let image = bitmap.cgImage else { throw nativeFailure("No image for \(name)") }
            let width = image.width, height = image.height
            var pixels = [UInt32](repeating: 0, count: width * height)
            let drew: Bool = pixels.withUnsafeMutableBytes { raw in
                guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
                var background = NSColor.windowBackgroundColor.cgColor
                window.effectiveAppearance.performAsCurrentDrawingAppearance {
                    background = (window.backgroundColor ?? NSColor.windowBackgroundColor).usingColorSpace(.sRGB)?.cgColor ?? background
                }
                context.setFillColor(background)
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                if let flat = context.makeImage(), let png = NSBitmapImageRep(cgImage: flat).representation(using: .png, properties: [:]) {
                    try? png.write(to: shots.appendingPathComponent(name + ".png"))
                }
                return true
            }
            guard drew else { throw nativeFailure("Could not flatten \(name)") }
            let scale = max(frame.bounds.height, 1) > 0 ? CGFloat(height) / frame.bounds.height : 2
            return Picture(width: width, height: height, pixels: pixels, scale: scale)
        }
        func rgb(_ value: UInt32) -> (Int, Int, Int) {
            let v = UInt32(bigEndian: value)
            return (Int((v >> 24) & 0xff), Int((v >> 16) & 0xff), Int((v >> 8) & 0xff))
        }
        func hex(_ c: (Int, Int, Int)) -> String { String(format: "#%02x%02x%02x", c.0, c.1, c.2) }
        func dominant(_ picture: Picture, _ rect: (x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat)) -> (Int, Int, Int) {
            let s = picture.scale
            let x0 = max(0, Int(rect.x * s)), y0 = max(0, Int(rect.y * s))
            let x1 = min(picture.width, Int((rect.x + rect.w) * s)), y1 = min(picture.height, Int((rect.y + rect.h) * s))
            var counts: [UInt32: Int] = [:]
            guard y1 > y0, x1 > x0 else { return (0, 0, 0) }
            for y in stride(from: y0, to: y1, by: 2) {
                for x in stride(from: x0, to: x1, by: 2) { counts[picture.pixels[y * picture.width + x], default: 0] += 1 }
            }
            return rgb(counts.max { $0.value < $1.value }?.key ?? 0)
        }
        func near(_ color: (Int, Int, Int), _ target: ThemeRGB, _ slack: Int = 18) -> Bool {
            let r = Int((target.red * 255).rounded()), g = Int((target.green * 255).rounded()), b = Int((target.blue * 255).rounded())
            return abs(color.0 - r) <= slack && abs(color.1 - g) <= slack && abs(color.2 - b) <= slack
        }
        func sameSide(_ title: (Int, Int, Int), _ body: (Int, Int, Int), dark: Bool) -> Bool {
            func lum(_ c: (Int, Int, Int)) -> Double {
                func lin(_ v: Int) -> Double { let x = Double(v) / 255; return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
                return 0.2126 * lin(c.0) + 0.7152 * lin(c.1) + 0.0722 * lin(c.2)
            }
            let bar = lum(title), room = lum(body)
            return dark ? (bar < 0.2 && room < 0.2) : (bar > 0.45 && room > 0.45)
        }
        func sample(_ picture: Picture) -> (title: (Int, Int, Int), bar: (Int, Int, Int), side: (Int, Int, Int), room: (Int, Int, Int)) {
            (dominant(picture, (180, 0, 500, 22)), dominant(picture, (180, 28, 500, 26)), dominant(picture, (16, 120, 180, 220)), dominant(picture, (420, 160, 360, 280)))
        }
        func regions(_ picture: Picture, _ palette: ThemePalette, _ name: String) {
            let part = sample(picture)
            let dark = !palette.isLight
            check(sameSide(part.title, part.room, dark: dark) && sameSide(part.bar, part.side, dark: dark), "\(name): title bar, staging bar, sidebar and room are \(dark ? "Midnight" : "Parchment") together (title \(hex(part.title)), bar \(hex(part.bar)), sidebar \(hex(part.side)), room \(hex(part.room)))")
            check(near(part.title, palette.window) || near(part.title, palette.surface) || near(part.title, palette.sidebar), "\(name): the title bar is that palette, not the other one (\(hex(part.title)))")
        }
        /// Setup's own light values are not the room palette. They still have to be one appearance.
        func oneAppearance(_ picture: Picture, dark: Bool, _ name: String) {
            let part = sample(picture)
            check(sameSide(part.title, part.room, dark: dark) && sameSide(part.bar, part.side, dark: dark), "\(name): title bar and the page are \(dark ? "dark" : "light") together (title \(hex(part.title)), page \(hex(part.room)))")
        }

        let roomSize = NSSize(width: 1100, height: 720)
        func hostRoom() -> (AppearanceShotWindow, NSHostingView<AnyView>) {
            let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).frame(width: roomSize.width, height: roomSize.height)))
            host.frame = NSRect(origin: .zero, size: roomSize)
            let window = AppearanceShotWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Silkwire"
            window.contentView = host
            return (window, host)
        }

        // Fresh library, light Mac. Appearance is already set; the first layout must match.
        setMac(dark: false)
        defaults.removeObject(forKey: ThemeChoice.storageKey)
        AppearanceFollow.shared.applySaved()
        let (lightWindow, lightHost) = hostRoom()
        lightHost.layoutSubtreeIfNeeded()
        check(NSApp.appearance?.name == .aqua && lightWindow.appearance?.name == .aqua, "the first layout on a light Mac is already Parchment, before the window is shown")
        lightWindow.orderFront(nil)
        pump(0.6)
        guard !NSApp.isActive, lightWindow.frame.maxX < 0 || lightWindow.frame.maxY < 0 else { throw nativeFailure("Light window left the offscreen area") }
        let freshLight = try capture(lightWindow, "fresh-light")
        regions(freshLight, .parchment, "fresh light Mac")
        check(defaults.object(forKey: ThemeChoice.storageKey) == nil, "opening the window still does not save a choice")

        SettingsNavigation.shared.show(.appearance)
        let settingsSize = NSSize(width: 980, height: 640)
        let settingsHost = NSHostingView(rootView: UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: settingsSize).silkwireAppearance())
        settingsHost.frame = NSRect(origin: .zero, size: settingsSize)
        let settingsWindow = AppearanceShotWindow(contentRect: settingsHost.bounds, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        settingsWindow.isReleasedWhenClosed = false
        settingsWindow.title = "Settings"
        settingsWindow.contentView = settingsHost
        settingsWindow.orderFront(nil)
        pump(0.5)
        guard settingsWindow.frame.maxX < 0 || settingsWindow.frame.maxY < 0 else { throw nativeFailure("Settings window left the offscreen area") }
        check(defaults.object(forKey: ThemeChoice.storageKey) == nil, "opening Settings does not save a choice")
        check(settingsWindow.appearance?.name == .aqua && lightWindow.appearance?.name == .aqua, "Settings and the room share the light appearance")

        guard let composer = ComposerFocus.field(for: store.conversation.id, in: lightWindow) else { throw nativeFailure("The room composer was not on screen") }
        lightWindow.makeFirstResponder(composer)
        composer.insertText(" — still typing")
        pump(0.05)
        let typed = composer.string
        check(typed.contains("Unsent draft") && typed.contains("still typing"), "the unsent draft is in the composer (\(typed))")
        func findField(_ view: NSView, label: String) -> NSTextField? {
            if let field = view as? NSTextField, field.placeholderString == label || field.accessibilityLabel() == label { return field }
            for child in view.subviews { if let found = findField(child, label: label) { return found } }
            return nil
        }
        let search = findField(settingsHost, label: "Search settings")
        check(search != nil, "Settings search is on screen")
        search?.stringValue = "theme"
        let searchBefore = search?.stringValue

        setMac(dark: true)
        AppearanceFollow.shared.macChanged()
        pump(0.45)
        check(NSApp.appearance?.name == .darkAqua && lightWindow.appearance?.name == .darkAqua && settingsWindow.appearance?.name == .darkAqua, "a light-to-dark Mac switch updates the room and Settings together")
        check(composer.string == typed, "the unsent draft survives the switch to dark")
        check(SettingsNavigation.shared.section == .appearance, "Settings stays on Appearance")
        check(search?.stringValue == searchBefore, "the Settings search text survives the switch to dark")
        let darkShot = try capture(lightWindow, "live-draft-dark")
        regions(darkShot, .midnight, "live switch to dark, draft open")
        let settingsDark = try capture(settingsWindow, "settings-dark")
        let settingsTitle = dominant(settingsDark, (200, 0, 400, 28))
        check(sameSide(settingsTitle, dominant(settingsDark, (280, 120, 400, 200)), dark: true), "Settings title bar and page go Midnight together (\(hex(settingsTitle)))")

        // Neither AppKit nor SwiftUI changes its color scheme between these two
        // palettes. Verify pixels in the existing windows and keep the same editor.
        func themePicker(_ view: NSView) -> NSSegmentedControl? {
            if let picker = view as? NSSegmentedControl, picker.segmentCount == ThemeChoice.allCases.count { return picker }
            for child in view.subviews { if let picker = themePicker(child) { return picker } }
            return nil
        }
        func checkDarkSwitch(_ choice: ThemeChoice) throws {
            guard let picker = themePicker(settingsHost), let index = ThemeChoice.allCases.firstIndex(of: choice) else {
                throw nativeFailure("Missing Settings theme picker")
            }
            picker.selectedSegment = index
            check(picker.sendAction(picker.action, to: picker.target), "the Settings picker sent the change")
            pump(0.45)
            check(defaults.string(forKey: ThemeChoice.storageKey) == choice.rawValue && AppearanceFollow.shared.choice == choice && picker.selectedSegment == index,
                  "the picker saves and applies \(choice.title)")
            let palette = choice.palette(systemIsDark: true)
            let roles: [(String, Color, ThemeRGB)] = [
                ("Settings links", SettingsInk.link, palette.dark.link),
                ("Permissions", SettingsInk.permissionFill, palette.dark.permissionFill),
                ("Workbench", WB.surf, palette.card),
                ("Workbench cards", WB.surf2, palette.dark.controlCard),
                ("Settings cards", SettingsInk.cardRaised, palette.dark.controlCard),
                ("Setup", SetupColors.card, palette.dark.controlCard),
                ("your messages", SilkwireTheme.jasonBubble, palette.jasonBubble),
                ("teammate messages", SilkwireTheme.agentBubble, palette.agentBubble),
                ("Alexandria", SilkwireTheme.reading, palette.reading),
                ("Future", SilkwireTheme.northStarsFill, palette.dark.accentCard),
                ("Send", SilkwireTheme.sendFill, palette.sendFill),
                ("Staging label", SilkwireTheme.stagingTint, palette.stagingTint),
                ("Staging controls", SilkwireTheme.stagingControls, choice == .phosphor ? palette.accent : palette.stagingTint)
            ]
            lightWindow.effectiveAppearance.performAsCurrentDrawingAppearance {
                for (name, color, expected) in roles {
                    guard let c = NSColor(color).usingColorSpace(.sRGB) else { check(false, name + " color unavailable"); continue }
                    let channels = (Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
                    check(near(channels, expected, 1), "\(choice.title) applies to \(name)")
                }
            }
            let picture = try capture(lightWindow, "live-" + choice.rawValue)
            let settings = try capture(settingsWindow, "settings-" + choice.rawValue)
            let parts = sample(picture)
            let side = dominant(settings, (15, 120, 185, 290))
            // Beta 16 polish (sampling spot): since Beta 16 part B the top bar runs up through the
            // title bar as one band (0 to about 70 pt at x 530) in the palette's surface colour. The
            // title strip is that band, and the old top-bar spot (58 to 88 pt) now falls in the room.
            let toolbar = dominant(picture, (530, 26, 100, 20))
            check(near(parts.title, palette.surface, 4), "\(choice.title) repaints the window frame (\(hex(parts.title)))")
            check(near(parts.side, palette.sidebar, 4) && near(toolbar, palette.surface, 5),
                  "\(choice.title) repaints the sidebar and top bar (\(hex(parts.side)), \(hex(toolbar)))")
            check(near(parts.room, palette.card, 4), "\(choice.title) repaints the room (\(hex(parts.room)))")
            check(near(side, palette.sidebar, 4), "\(choice.title) repaints open Settings (\(hex(side)))")
            check(ComposerFocus.field(for: store.conversation.id, in: lightWindow) === composer && composer.string == typed,
                  "\(choice.title) keeps the same editor and unsent draft")
            check(SettingsNavigation.shared.section == .appearance && search?.stringValue == searchBefore, "Settings stays on Appearance with its search intact")
        }
        try checkDarkSwitch(.phosphor)
        setMac(dark: false)
        AppearanceFollow.shared.macChanged()
        check(AppearanceFollow.shared.choice == .phosphor && NSApp.appearance?.name == .darkAqua, "Phosphor stays dark when the Mac changes")
        setMac(dark: true)
        AppearanceFollow.shared.macChanged()
        try checkDarkSwitch(.midnight)
        defaults.removeObject(forKey: ThemeChoice.storageKey)
        AppearanceFollow.shared.applySaved()
        setMac(dark: false)
        AppearanceFollow.shared.macChanged()
        pump(0.45)
        check(NSApp.appearance?.name == .aqua && lightWindow.appearance?.name == .aqua && settingsWindow.appearance?.name == .aqua, "a dark-to-light Mac switch updates the room and Settings together")
        check(composer.string == typed && store.conversation.draft.contains("still typing"), "the unsent draft survives the switch back to light and is still unsent")
        check(SettingsNavigation.shared.section == .appearance && search?.stringValue == searchBefore, "Settings stays where it was, search included")
        check(defaults.object(forKey: ThemeChoice.storageKey) == nil, "following the Mac still saves nothing")
        let lightAgain = try capture(lightWindow, "live-draft-light")
        regions(lightAgain, .parchment, "live switch back to light, draft open")
        _ = try capture(settingsWindow, "settings-light")
        settingsWindow.orderOut(nil); settingsWindow.contentView = nil; settingsWindow.close()
        lightWindow.orderOut(nil); lightWindow.contentView = nil; lightWindow.close()
        pump(0.1)

        // Saved Midnight on a light Mac stays Midnight for the whole window, and a Mac switch does not rewrite it.
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        setMac(dark: false)
        AppearanceFollow.shared.applySaved()
        let (savedWindow, _) = hostRoom()
        savedWindow.orderFront(nil)
        pump(0.55)
        guard savedWindow.frame.maxX < 0 || savedWindow.frame.maxY < 0 else { throw nativeFailure("Saved-Midnight window left the offscreen area") }
        check(NSApp.appearance?.name == .darkAqua && savedWindow.appearance?.name == .darkAqua, "a saved Midnight on a light Mac is Midnight")
        let savedShot = try capture(savedWindow, "saved-midnight-on-light")
        regions(savedShot, .midnight, "saved Midnight on a light Mac")
        setMac(dark: true)
        AppearanceFollow.shared.macChanged()
        pump(0.3)
        setMac(dark: false)
        AppearanceFollow.shared.macChanged()
        pump(0.3)
        check(NSApp.appearance?.name == .darkAqua && defaults.string(forKey: ThemeChoice.storageKey) == "midnight", "switching the Mac does not change a saved Midnight or rewrite it")
        savedWindow.close()
        defaults.removeObject(forKey: ThemeChoice.storageKey)

        // Fresh library on a dark Mac.
        setMac(dark: true)
        AppearanceFollow.shared.applySaved()
        check(NSApp.appearance?.name == .darkAqua, "with nothing saved, a dark Mac is Midnight before the window is shown")
        let (darkWindow, darkHost) = hostRoom()
        darkHost.layoutSubtreeIfNeeded()
        check(darkWindow.appearance?.name == .darkAqua, "the first layout on a dark Mac is already Midnight")
        darkWindow.orderFront(nil)
        pump(0.55)
        guard darkWindow.frame.maxX < 0 || darkWindow.frame.maxY < 0 else { throw nativeFailure("Dark window left the offscreen area") }
        let freshDark = try capture(darkWindow, "fresh-dark")
        regions(freshDark, .midnight, "fresh dark Mac")
        check(defaults.object(forKey: ThemeChoice.storageKey) == nil, "a dark Mac still saves no choice")
        darkWindow.close()

        // Halfway through setup: a name and a project intro typed, not submitted.
        var setupState = SetupState()
        setupState.resumeStep = "name"
        try SetupModel.persist(setupState)
        SetupModel.shared.reload()
        let driver = OnboardingTestDriver()
        OnboardingView.testDriver = driver
        defer { OnboardingView.testDriver = nil }
        setMac(dark: false)
        AppearanceFollow.shared.applySaved()
        let setupHost = NSHostingView(rootView: OnboardingView(store: store, setup: SetupModel.shared).silkwireAppearance())
        setupHost.frame = NSRect(x: 0, y: 0, width: 960, height: 640)
        let setupWindow = AppearanceShotWindow(contentRect: setupHost.bounds, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        setupWindow.isReleasedWhenClosed = false
        setupWindow.title = "Set Up Silkwire"
        setupWindow.contentView = setupHost
        setupWindow.orderFront(nil)
        pump(0.6)
        guard setupWindow.frame.maxX < 0 || setupWindow.frame.maxY < 0 else { throw nativeFailure("Setup window left the offscreen area") }
        guard let reading = driver.read?() else { throw nativeFailure("Setup did not register its driver") }
        check(reading.step == .name, "setup reopened on Your name")
        driver.setName?("Ada Lovelace")
        pump(0.2)
        driver.show?(.project)
        driver.setProjectName?("Field Press")
        pump(0.2)
        driver.setPurpose?("A small press for field notes.")
        pump(0.35)
        func textViews(_ view: NSView) -> [NSTextView] {
            (view as? NSTextView).map { [$0] } ?? [] + view.subviews.flatMap { textViews($0) }
        }
        guard let intro = textViews(setupHost).first(where: { $0.string.contains("field notes") }) else { throw nativeFailure("The project intro was not on screen") }
        setupWindow.makeFirstResponder(intro)
        intro.insertText(" Unsent.")
        pump(0.15)
        let introText = intro.string
        let nameText = driver.read?().name ?? ""
        let step = driver.read?().step
        check(nameText == "Ada Lovelace" && introText.contains("field notes") && introText.contains("Unsent") && step == .project, "name and intro are typed on the project step and not submitted")
        check(AgentBriefing.loadProfile().preferredName.isEmpty && SetupModel.shared.state.resumeStep == "name" && SetupModel.shared.state.projectPurpose == nil && !SetupModel.shared.state.completed, "nothing was saved and setup did not advance")
        let setupLight = try capture(setupWindow, "setup-light")
        oneAppearance(setupLight, dark: false, "setup on a light Mac")

        setMac(dark: true)
        AppearanceFollow.shared.macChanged()
        pump(0.4)
        let introAfterDark = textViews(setupHost).first(where: { $0.string.contains("field notes") })?.string
        check(driver.read?().step == .project && driver.read?().name == "Ada Lovelace" && introAfterDark == introText, "Light to dark keeps the setup step, the name and the intro")
        check(AgentBriefing.loadProfile().preferredName.isEmpty && !SetupModel.shared.state.completed, "the dark switch still does not submit setup")
        let setupDark = try capture(setupWindow, "setup-dark")
        oneAppearance(setupDark, dark: true, "setup after switching to dark")

        setMac(dark: false)
        AppearanceFollow.shared.macChanged()
        pump(0.4)
        let introAfterLight = textViews(setupHost).first(where: { $0.string.contains("field notes") })?.string
        check(driver.read?().step == .project && driver.read?().name == "Ada Lovelace" && introAfterLight == introText, "switching back to light keeps the same step and the typed text")
        check(SetupModel.shared.state.resumeStep == "name" && SetupModel.shared.state.projectPurpose == nil, "setup is still unsubmitted after both switches")
        _ = try capture(setupWindow, "setup-light-again")
        setupWindow.close()

        // The palettes themselves were not edited: Midnight's frame and Parchment's window are CC2's values.
        check(ThemePalette.midnight.window == ThemeRGB(hex: 0x121019) && ThemePalette.midnight.surface == ThemeRGB(hex: 0x0f0e15), "Midnight's palette is unchanged")
        check(ThemePalette.parchment.window == ThemeRGB(red: 0.937, green: 0.902, blue: 0.824), "Parchment's window color is unchanged")

        print("Screenshots: \(shots.path)")
        print("AppearanceFollowTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
