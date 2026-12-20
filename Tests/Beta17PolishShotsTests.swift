import AppKit
import Foundation
import ObjectiveC
import SwiftUI

// Beta 17 polish, items 1 and 2: pictures in Midnight, Parchment and Phosphor, and the fills behind
// the system's filled buttons and segmented pickers, read from the drawn pixels.
// Every picture is the app's own view, drawn offscreen with a disposable library, in the window or
// sheet tint it really has. Nothing is connected, sent, imported or installed.
// SILKWIRE_BETA17_SHOTS=<folder> is required: the pictures are the point. The same file runs on
// c1e7cecf (its "FILL" lines are the before numbers; its Midnight checks fail there, as they should).

@MainActor fileprivate final class QuietTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-beta17-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("This fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}
fileprivate final class ShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    // What AppKit's own controls (the segmented picker) ask their window before drawing in color.
    @objc(_hasActiveAppearance) func beta17_activeAppearance() -> Bool { true }
    @objc(_hasActiveAppearanceIgnoringKeyFocus) func beta17_activeIgnoringKey() -> Bool { true }
    @objc(_hasKeyAppearance) func beta17_keyAppearance() -> Bool { true }
    @objc(hasKeyAppearance) func beta17_key() -> Bool { true }
    @objc(_hasMainAppearance) func beta17_mainAppearance() -> Bool { true }
    @objc(hasMainAppearance) func beta17_main() -> Bool { true }
    @objc(_hasActiveControls) func beta17_activeControls() -> Bool { true }
}
/// System controls draw grey in an inactive app. The process really stays inactive and offscreen; its
/// own views are told it is in front, so they draw the colors a person sees.
extension NSApplication {
    @objc fileprivate var beta17_isActive: Bool { true }
    @objc fileprivate var beta17_keyWindow: NSWindow? { windows.last { $0 is ShotWindow } }
    fileprivate static func drawAsActive() {
        for (old, new) in [(#selector(getter: NSApplication.isActive), #selector(getter: NSApplication.beta17_isActive)),
                           (#selector(getter: NSApplication.keyWindow), #selector(getter: NSApplication.beta17_keyWindow)), (#selector(getter: NSApplication.mainWindow), #selector(getter: NSApplication.beta17_keyWindow))] {
            if let a = class_getInstanceMethod(NSApplication.self, old), let b = class_getInstanceMethod(NSApplication.self, new) { method_setImplementation(a, method_getImplementation(b)) }
        }
    }
}
/// "Choose vault…" opens the system's folder panel. Here it answers the fixture vault without ever appearing.
fileprivate enum VaultPanel { nonisolated(unsafe) static var answer: URL? }
extension NSSavePanel {
    @objc fileprivate func beta17_runModal() -> NSApplication.ModalResponse { .OK }
    @objc fileprivate var beta17_url: URL? { VaultPanel.answer }
}

/// A screen nobody uses: the Permissions page only needs something to ask.
@MainActor fileprivate final class NoScreen: ComputerDriving {
    var backendName = "synthetic"; var lastSyntheticEvent = Date.distantPast
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "None", bundleID: nil, windowTitle: nil) }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { throw nativeFailure("No screen here") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { throw nativeFailure("No screen here") }
}
fileprivate struct Picture {
    static let scale: CGFloat = 2
    let width: Int, height: Int, data: [UInt8], image: CGImage
    @MainActor init?(_ view: NSView, crop: CGRect? = nil) {
        view.layoutSubtreeIfNeeded(); view.display()
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * Self.scale), pixelsHigh: Int(view.bounds.height * Self.scale), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: .sRGB) else { return nil }
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        guard var made = rep.cgImage else { return nil }
        if let crop, let part = made.cropping(to: CGRect(x: crop.minX * Self.scale, y: crop.minY * Self.scale, width: crop.width * Self.scale, height: crop.height * Self.scale)) { made = part }
        width = made.width; height = made.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // On the window's own background, which shows through the glass and glow a view leaves clear.
        let whole = CGRect(x: 0, y: 0, width: width, height: height)
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            context.setFillColor((view.window?.backgroundColor ?? .black).usingColorSpace(.sRGB)?.cgColor ?? .black); context.fill(whole)
        }
        context.draw(made, in: whole)
        guard let flat = context.makeImage() else { return nil }
        data = bytes; image = flat
    }
    /// Rows holding an unbroken run of this color at least 12 points long: a fill, not text or an outline.
    func rows(of color: ThemeRGB, within tolerance: Int = 10) -> Int {
        let want = [color.red, color.green, color.blue].map { Int(($0 * 255).rounded()) }, long = Int(12 * Self.scale)
        var found = 0
        for y in 0..<height {
            var run = 0
            for x in 0..<width {
                let i = (y * width + x) * 4
                if abs(Int(data[i]) - want[0]) <= tolerance && abs(Int(data[i + 1]) - want[1]) <= tolerance && abs(Int(data[i + 2]) - want[2]) <= tolerance {
                    run += 1; if run >= long { found += 1; break }
                } else { run = 0 }
            }
        }
        return found
    }
    /// The color most of the picture has (its background).
    var background: String {
        var tally: [Int: Int] = [:]
        for i in stride(from: 0, to: data.count, by: 4 * 7) { tally[Int(data[i]) << 16 | Int(data[i + 1]) << 8 | Int(data[i + 2]), default: 0] += 1 }
        return tally.max { $0.value < $1.value }.map { String(format: "#%06x", $0.key) } ?? "?"
    }
    func save(_ name: String, in folder: URL) {
        if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? png.write(to: folder.appendingPathComponent(name + ".png")) }
    }
}

@main struct Beta17PolishShotsTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) } }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApp.setActivationPolicy(.prohibited)
        guard let out = ProcessInfo.processInfo.environment["SILKWIRE_BETA17_SHOTS"] else { print("Set SILKWIRE_BETA17_SHOTS to a folder for the pictures."); exit(2) }
        let files = FileManager.default, shots = URL(fileURLWithPath: out, isDirectory: true)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("beta17-shots-" + UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        for (old, new) in [(#selector(NSSavePanel.runModal), #selector(NSSavePanel.beta17_runModal)), (#selector(getter: NSSavePanel.url), #selector(getter: NSSavePanel.beta17_url))] {
            for type in [NSSavePanel.self, NSOpenPanel.self] { if let a = class_getInstanceMethod(type, old), let b = class_getInstanceMethod(NSSavePanel.self, new) { method_setImplementation(a, method_getImplementation(b)) } }
        }
        NSApplication.drawAsActive()
        for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) }
        AgentTestWorkbench.recording = true
        func spin(_ n: Int = 3) { for _ in 0..<n { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) } }
        func pump(_ seconds: Double) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
        }

        // MARK: Fixtures
        func library(_ name: String) throws -> URL {
            let folder = root.appendingPathComponent(name); try files.createDirectory(at: folder, withIntermediateDirectories: true)
            SetupModel.folderOverride = folder.appendingPathComponent("Setup", isDirectory: true)
            AgentBriefing.folderOverride = folder.appendingPathComponent("About You", isDirectory: true)
            UserIdentity.invalidate(); return folder
        }
        func open(_ folder: URL, _ workspace: ConversationWorkspace?) throws -> ConversationStore {
            if var workspace { workspace.environment = "staging"; try JSONEncoder().encode(workspace).write(to: folder.appendingPathComponent("workspace.json")) }
            let env = WorkspaceEnvironment(staging: true, library: folder)
            let store = ConversationStore(directory: folder, transportFactory: { _, _ in QuietTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
            guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
            return store
        }
        var project = Project(); project.name = "Launch"; project.participants = ["claude", "codex"]; project.autoPlaceholder = false; project.expanded = true
        project.trustedStaging = true
        let source = root.appendingPathComponent("App Source"); try files.createDirectory(at: source, withIntermediateDirectories: true)
        var folder = ProjectFolder(name: "App Source", path: source.path, bookmark: Data("fixture".utf8)); folder.builderAllowed = true
        project.folders = [folder]
        var team = Conversation(); team.title = "Launch page"; team.projectID = project.id; team.recipient = "team"; team.roomMembers = ["claude", "codex"]
        team.messages = [Message(author: "Jason", text: "Where are we on the launch page?", state: "sent", createdAt: Date(timeIntervalSinceNow: -900)),
                         Message(author: "Claude", text: "The copy is done and the pictures are in.\n\nTwo things left:\n\n- one more look at the opening paragraph\n- a wide-window check of the gallery\n\nI'd call it finished after that.", state: "completed", createdAt: Date(timeIntervalSinceNow: -840)),
                         Message(author: "Codex", text: "Agreed. I'll take the gallery.", state: "completed", createdAt: Date(timeIntervalSinceNow: -800))]
        team.draft = "Let's look at the opening paragraph together."
        var old = Conversation(); old.title = "Old notes"; old.projectID = project.id; old.recipient = "team"; old.roomMembers = ["claude", "codex"]; old.archived = true
        old.messages = [Message(author: "Jason", text: "These notes are finished.", state: "sent", createdAt: Date(timeIntervalSinceNow: -90_000))]
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.completionChime = false; preferences.grok.created = false
        preferences.addedTeammates = ["claude", "codex"]
        func workspace(_ active: Conversation) -> ConversationWorkspace { ConversationWorkspace(activeID: active.id, conversations: [team, old], projects: [project], preferences: preferences) }

        let usedFolder = try library("Used")
        try SetupModel.persist(SetupState(completed: true)); SetupModel.shared.reload()
        try SetupModel.shared.setName("Jason", share: false)
        try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder)
        let store = try open(usedFolder, workspace(team)); defer { store.shutdown() }
        let pageID = UUID()
        store.saveLibraryPage(id: pageID, section: LibrarySection.shared.rawValue, title: "How we launch", body: "# How we launch\n\nOne page, one voice, one last look.", baseRevision: nil)
        let vault = root.appendingPathComponent("Fixture vault"); try files.createDirectory(at: vault.appendingPathComponent("Ideas"), withIntermediateDirectories: true)
        for n in 1...4 { try "# Note \(n)\n\nA synthetic note.".write(to: vault.appendingPathComponent(n < 3 ? "Note \(n).md" : "Ideas/Note \(n).md"), atomically: true, encoding: .utf8) }
        var vaults = 0
        /// Each picture gets its own vault: one already imported has nothing left to import.
        func freshVault() { vaults += 1; let copy = root.appendingPathComponent("Vault \(vaults)"); try? files.copyItem(at: vault, to: copy); VaultPanel.answer = copy }

        // MARK: Windows
        let defaults = SilkwireDefaults.store
        func setTheme(_ theme: ThemeChoice, _ window: NSWindow) {
            defaults.set(theme.rawValue, forKey: ThemeChoice.storageKey)
            AppearanceFollow.shared.applySaved()
            window.appearance = NSAppearance(named: theme == .parchment ? .aqua : .darkAqua); NSApp.appearance = window.appearance
            window.titlebarAppearsTransparent = true; window.backgroundColor = SilkwireTheme.windowNSColor
            spin(4)
        }
        func host<V: View>(_ view: V, _ size: CGSize?, _ theme: ThemeChoice) -> (NSWindow, NSView) {
            let hosting = NSHostingView(rootView: AnyView(view.environment(\.colorScheme, theme == .parchment ? .light : .dark).environment(\.controlActiveState, .key)))
            hosting.frame = CGRect(origin: .zero, size: size ?? hosting.fittingSize)
            let window = ShotWindow(contentRect: hosting.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = hosting
            window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            setTheme(theme, window); hosting.appearance = window.appearance
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
            spin(8); pump(0.3)
            return (window, hosting)
        }
        func close(_ window: NSWindow) {
            if window.frame.maxX >= 0 && window.frame.maxY >= 0 || NSRunningApplication.current.isActive { check(false, "the picture window stayed offscreen") }
            window.orderOut(nil); window.contentView = nil; window.close(); spin(2)
        }
        /// Clicks a control found by its label, with real mouse events at its middle (or near its left edge).
        func press(_ label: String, _ window: NSWindow, _ view: NSView, atLeft: Bool = false) {
            guard let frame = frame(of: [label], in: view) else { check(false, "found “\(label)” among \(labels(in: view).prefix(30))"); return }
            let x = atLeft ? frame.minX + 8 : frame.midX
            let at = view.convert(NSPoint(x: x, y: view.isFlipped ? frame.midY : view.bounds.height - frame.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { NSApp.postEvent(event, atStart: false) }
            }
            pump(1.2)
        }
        let lavender = ThemeRGB(hex: 0xb696fc), purple = ThemeRGB(hex: 0x6f4fe6), orange = ThemeRGB(red: 1, green: 0.584, blue: 0)
        let white = ThemeRGB(red: 1, green: 1, blue: 1), themes: [ThemeChoice] = [.midnight, .parchment, .phosphor]
        /// Saves the picture, then reads the fill inside the control's own frame, found by its label.
        func record(_ name: String, _ theme: ThemeChoice, _ view: NSView, _ control: String, wants: ThemeRGB?) {
            let palette = theme.palette(systemIsDark: true)
            Picture(view)?.save(name + "-" + theme.rawValue, in: shots)
            guard let frame = frame(of: [control], in: view), let picture = Picture(view, crop: frame.insetBy(dx: -4, dy: -4).intersection(view.bounds)) else { check(false, "\(name), \(theme.title): “\(control)” was found among \(labels(in: view).prefix(40))"); return }
            picture.save(name + "-" + theme.rawValue + "-control", in: shots)
            let counts = [("lavender", lavender), ("purple", purple), ("accent", palette.accent), ("staging", palette.stagingTint), ("primary", palette.dark.primaryFill), ("permission", palette.dark.permissionFill)].map { ($0.0, picture.rows(of: $0.1)) }.filter { $0.1 > 0 }
            print("FILL \(name) \(theme.rawValue) “\(control)”: commonest \(picture.background); " + (counts.isEmpty ? "none of the theme's fills" : counts.map { "\($0.0) \($0.1)" }.joined(separator: ", ")))
            if let wants {
                check(picture.rows(of: wants) >= 8, "\(name), \(theme.title): “\(control)” has the expected fill (\(picture.rows(of: wants)) rows)")
                if theme == .midnight { check(picture.rows(of: lavender) == 0, "\(name), Midnight: “\(control)” has no lavender left (\(picture.rows(of: lavender)) rows)") }
            }
        }
        func wanted(_ theme: ThemeChoice) -> ThemeRGB { theme == .midnight ? purple : theme.palette(systemIsDark: true).accent }

        // MARK: 1. The two named controls, and the pages they're on
        let only = ProcessInfo.processInfo.environment["SILKWIRE_BETA17_ONLY"]
        let settingsSize = CGSize(width: 1184, height: 794)
        func settings(_ section: AppSettingsSection, _ theme: ThemeChoice, teammate: String = "all") -> (NSWindow, NSView) {
            SettingsNavigation.shared.show(section, teammate: teammate)
            return host(UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: settingsSize), settingsSize, theme)
        }
        for theme in themes where only == nil || only == "look" {
            for (name, section, control) in [("1-settings-theme-picker", AppSettingsSection.appearance, theme.title), ("1-settings-run-check", .preflight, "Run check")] {
                let (window, view) = settings(section, theme)
                record(name, theme, view, control, wants: wanted(theme))
                close(window)
            }
        }

        // MARK: 2. Settings, a room and the typing box, in each theme
        for theme in themes where only == nil || only == "look" {
            let (settingsWindow, settingsView) = settings(.general, theme)
            if let picture = Picture(settingsView) { picture.save("2-settings-\(theme.rawValue)", in: shots); print("BACKGROUND settings \(theme.rawValue) \(picture.background)") }
            close(settingsWindow)
            defaults.removeObject(forKey: "silo.deck.v1")
            let (window, view) = host(ConversationView(store: store, notifications: CompletionNotifications()), CGSize(width: 1280, height: 860), theme)
            if let picture = Picture(view) { picture.save("2-room-\(theme.rawValue)", in: shots); print("BACKGROUND room \(theme.rawValue) \(picture.background)") }
            if let field = ComposerFocus.field(for: team.id, in: window) {
                let frame = field.convert(field.visibleRect, to: view).insetBy(dx: -34, dy: -60)
                let top = view.isFlipped ? frame.minY : view.bounds.height - frame.maxY
                if let picture = Picture(view, crop: CGRect(x: frame.minX, y: top, width: frame.width, height: frame.height).intersection(view.bounds)) { picture.save("2-typing-box-\(theme.rawValue)", in: shots); print("BACKGROUND typing box \(theme.rawValue) \(picture.background)") }
            } else { check(false, "\(theme.title): the typing box was found") }
            close(window)
        }

        // MARK: 3. Every other filled button and segmented picker
        // `tint` is the tint each one's real parent sets: Settings and these sheets use the accent;
        // the room window uses orange in Staging and the accent in the public beta.
        func shoot<V: View>(_ name: String, _ control: String, _ theme: ThemeChoice, _ size: CGSize? = nil, wants: ThemeRGB?, act: ((NSWindow, NSView) -> Void)? = nil, _ view: V) {
            let (window, hosting) = host(view, size, theme)
            act?(window, hosting)
            record("3-" + name, theme, hosting, control, wants: wants)
            close(window)
        }
        if only == nil || only == "others" {
            // Opened one at a time with the store each needs.
            let seat = OpenRouterSeat(name: "Marie", job: "Research and drafting", model: "synthetic/guest-model")
            let remote = RemoteOpenClawConnection(name: "Hedy", host: "192.168.1.20", user: "openclaw", localPort: 18790, privateKeyPath: "/nonexistent/key", knownHostsPath: "/nonexistent/hosts")
            let emptyFolder = root.appendingPathComponent("Empty")
            var emptyStore: ConversationStore?
            defer { emptyStore?.shutdown() }
            for theme in themes {
                for edition in [AppEdition.staging, .beta] {
                    TestEdition.selected = edition; defer { TestEdition.selected = .staging }
                    let e = edition == .staging ? "staging" : "beta"
                    let palette = theme.palette(systemIsDark: true)
                    // In Staging the room window's controls stay orange (Phosphor: its accent), untouched.
                    let inRoom = edition == .beta ? wanted(theme) : (palette.dark.usesAccentControls && !palette.isLight ? palette.accent : palette.stagingTint)
                    let room = { AnyView(ConversationView(store: store, notifications: CompletionNotifications())) }
                    // The archived room's notice: "Restore to continue".
                    _ = store.selectConversation(old.id); defaults.removeObject(forKey: "silo.deck.v1")
                    shoot("restore-\(e)", "Restore to continue", theme, CGSize(width: 1280, height: 800), wants: inRoom, room())
                    _ = store.selectConversation(team.id); defaults.removeObject(forKey: "silo.deck.v1")
                    // Alexandria's page editor: "Save".
                    shoot("alexandria-save-\(e)", "Save", theme, CGSize(width: 1600, height: 860), wants: inRoom, act: { _, _ in
                        guard let state = AgentTestWorkbench.library, let page = store.libraryPages.first(where: { $0.id == pageID }) else { check(false, "Alexandria's page was found"); return }
                        state.show(page: pageID); pump(0.6); state.edit(page, projectID: project.id); pump(1)
                    }, room())
                    if let state = AgentTestWorkbench.library { state.drafts = [:]; state.editing = nil }
                    // The empty library: "Set Up Silkwire…".
                    if emptyStore == nil { emptyStore = try open(try library("Empty"), nil); check(emptyStore!.isBootstrapRoom(emptyStore!.conversation), "a new library opens on “Your rooms start here”") }
                    if let emptyStore { shoot("set-up-\(e)", "Set Up Silkwire…", theme, CGSize(width: 1280, height: 800), wants: inRoom, ConversationView(store: emptyStore, notifications: CompletionNotifications())) }
                    // Alexandria's vault import, in the room window's tint: choose, preview, done.
                    let sheet = { VaultImportSheet(store: store) { _ in }.modifier(RoomTint(edition: edition)).background(SilkwireTheme.surface) }
                    shoot("vault-choose-\(e)", "Choose vault…", theme, wants: inRoom, sheet())
                    shoot("vault-picker-\(e)", "The whole vault", theme, CGSize(width: 520, height: 420), wants: inRoom, act: { w, v in freshVault(); press("Choose vault…", w, v) }, sheet())
                    shoot("vault-import-\(e)", "Import all 4 notes", theme, CGSize(width: 520, height: 420), wants: inRoom, act: { w, v in freshVault(); press("Choose vault…", w, v) }, sheet())
                    shoot("vault-done-\(e)", "Open the Vaults shelf", theme, CGSize(width: 520, height: 420), wants: inRoom, act: { w, v in freshVault(); press("Choose vault…", w, v); press("Import all 4 notes", w, v) }, sheet())
                    // The same sheet really presented, as the room window presents it: it inherits the window's fill.
                    let (parent, _) = host(Color.clear.sheet(isPresented: .constant(true)) { VaultImportSheet(store: store) { _ in } }.modifier(RoomTint(edition: edition)), CGSize(width: 700, height: 500), theme)
                    pump(1)
                    if let presented = parent.attachedSheet, let content = presented.contentView {
                        record("3-vault-presented-\(e)", theme, content, "Choose vault…", wants: inRoom)
                        parent.endSheet(presented); presented.orderOut(nil)
                    } else { check(false, "the sheet was presented offscreen") }
                    close(parent)
                    // The team panel's OpenRouter sheet: "Add Marie".
                    shoot("openrouter-add-\(e)", "Add Marie", theme, wants: inRoom, OpenRouterAddSheet(seat: seat, roomTitle: "Launch page", messages: team.messages, confirm: { _, _ in }, cancel: {}).modifier(RoomTint(edition: edition)).background(SilkwireTheme.surface))
                }
                // Settings and the sheets that set their own accent: the same in both editions.
                shoot("openrouter-edit", "Save changes", theme, wants: wanted(theme), OpenRouterSetupView(store: store, existing: seat, done: {}).accentTint17().background(SilkwireTheme.surface))
                shoot("new-room", "Create Room", theme, wants: wanted(theme), act: { w, v in
                    if let field = first(NSTextField.self, in: v, where: { $0.isEditable }) { w.makeFirstResponder(field); field.currentEditor()?.insertText("Planning"); pump(0.4) }
                    press("Claude", w, v)
                }, NewRoomSheet(store: store, projectID: project.id).background(SilkwireTheme.surface))
                shoot("one-teammate", "Another chat with Claude", theme, wants: wanted(theme), SidebarOneTeammateSheet(choice: SidebarOneTeammateChoice(project: project.id, agent: "claude", name: "Claude"), anotherChat: {}, addTeammate: {}, close: {}).background(SilkwireTheme.surface))
                store.builderTaskDraft = "Add a line to the read-me"
                shoot("builder", "Start isolated build", theme, wants: nil, act: { w, v in
                    if let field = all(NSTextField.self, in: v).first(where: { $0.placeholderString == "Exact build command" || $0.isEditable }) { w.makeFirstResponder(field); field.currentEditor()?.insertText("make"); pump(0.4) }
                }, BuilderView(store: store).background(SilkwireTheme.surface))
                RemoteOpenClawCatalog.records = [remote]
                shoot("remote-connect", "Connect", theme, CGSize(width: 620, height: 420), wants: nil, act: { w, v in press("Allow this connection, use the Gateway token, and keep its sign-in in Keychain", w, v, atLeft: true) }, RemoteOpenClawConnectionsView(store: store, only: remote.agent).padding(20).accentTint17().background(SilkwireTheme.surface))
                RemoteOpenClawCatalog.records = []
                // Settings › Permissions: the audit log's "Show" picker, on that page's own tint.
                let center = ComputerControlCenter(root: root.appendingPathComponent("Computer Control " + theme.rawValue), driver: NoScreen(), live: false, initialIdle: 3600)
                shoot("permissions-audit-picker", "Everyone", theme, CGSize(width: 940, height: 2400), wants: nil, SettingsCardPage(title: "Permissions", systemToggles: true) { ComputerSettingsView(center: center, seats: ["claude", "codex"], room: { _ in nil }) }.accentTint17())
                // Setup's OpenRouter sheet opens outside the room window's tint, so it has the Mac's own accent color.
                shoot("setup-openrouter", "Save changes", theme, wants: nil, OpenRouterSetupView(store: store, existing: seat, done: {}).background(SilkwireTheme.surface))
                // The two that keep their own colors.
                shoot("keeps-red-and-orange", "Stop", theme, wants: nil, HStack(spacing: 20) {
                    Button("Stop") {}.buttonStyle(.borderedProminent).tint(.red)
                    Button(AskWords.once) {}.buttonStyle(.borderedProminent).tint(.orange)
                }.padding(24).background(SilkwireTheme.surface))
            }
        }

        // MARK: Contrast
        func line(_ name: String, _ a: ThemeRGB, _ b: ThemeRGB) -> Double { let v = ThemeRGB.contrast(a, b); print("CONTRAST \(name): " + String(format: "%.2f", v)); return v }
        _ = line("item 1 before, white on lavender", white, lavender)
        check(line("item 1 after, white on purple", white, purple) >= 4.5, "white text on the purple fill reads at the normal-text level (4.5:1)")
        check(ThemePalette.midnight.dark.primaryFill == purple && ThemePalette.midnight.accent == lavender, "the purple is Silkwire's own filled-button purple, and Midnight's accent is unchanged")
        // Every Phosphor text color on each near-black, against Beta 16's values: the same WCAG level or better.
        let p = ThemePalette.phosphor
        let inks: [(String, ThemeRGB)] = [("main text", p.ink), ("reading text", p.bodyInk), ("your text", p.userInk), ("secondary text", p.secondaryInk), ("settings text", p.dark.ink2), ("section titles", p.dark.sectionTitle), ("links", p.dark.link), ("accent", p.accent), ("questions", p.dark.question), ("success", p.success), ("attention", p.attention)]
            + p.identities.sorted { $0.key < $1.key }.map { ("name: " + $0.key, $0.value) }
        func level(_ v: Double) -> Int { v >= 7 ? 3 : v >= 4.5 ? 2 : v >= 3 ? 1 : 0 }
        for (ground, was, now) in [("surface", ThemeRGB(hex: 0x030a07), p.surface), ("well", ThemeRGB(hex: 0x000602), p.well), ("field", ThemeRGB(hex: 0x020805), p.dark.field)] {
            var low = Double.infinity, lowBefore = Double.infinity, dropped: [String] = []
            for (name, ink) in inks {
                let before = ThemeRGB.contrast(ink, was), after = ThemeRGB.contrast(ink, now)
                print("CONTRAST item 2, \(name) on \(ground): \(String(format: "%.2f → %.2f", before, after))")
                low = min(low, after); lowBefore = min(lowBefore, before)
                if level(after) < level(before) { dropped.append(name) }
            }
            check(dropped.isEmpty && low >= 7, "Phosphor \(ground): every text color keeps its level; the lowest is \(String(format: "%.2f", low)) (was \(String(format: "%.2f", lowBefore)))")
            check(now.green > now.red && now.green > now.blue, "Phosphor \(ground) is a green black")
        }
        check(p.well.relativeLuminance < p.dark.field.relativeLuminance && p.dark.field.relativeLuminance < p.surface.relativeLuminance && p.surface.relativeLuminance < p.sidebarFloor.relativeLuminance && p.sidebarFloor.relativeLuminance < p.window.relativeLuminance, "Phosphor keeps its order: well, field, page, sidebar floor, frame")

        print("Beta17PolishShotsTests: \(checks) checks, \(failures) failed")
        if failures > 0 { print("SUITE FAIL: Beta17PolishShotsTests"); exit(1) }
        print("SUITE PASS: Beta17PolishShotsTests")
    }
}

/// The room window's tint: orange in Staging, the accent in the public beta.
fileprivate struct RoomTint: ViewModifier {
    let edition: AppEdition
    func body(content: Content) -> some View {
        if edition == .staging { content.tint(SilkwireTheme.stagingControls) } else { content.accentTint17() }
    }
}
fileprivate extension View {
    /// What the room window sets around its content, and what Settings sets around its pages. On c1e7cecf
    /// that was the tint alone, so the base run there swaps this one line for `tint(SilkwireTheme.accent)`.
    func accentTint17() -> some View { accentTint() }
}
@MainActor fileprivate func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] { ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) } }
@MainActor fileprivate func first<T: NSView>(_ type: T.Type, in view: NSView, where test: (T) -> Bool) -> T? { all(type, in: view).first(where: test) }
@MainActor private func text(_ node: NSObject, _ key: String) -> String { (node.responds(to: NSSelectorFromString(key)) ? node.value(forKey: key) as? String : nil) ?? "" }
@MainActor private func nodes(_ node: NSObject, _ depth: Int = 0) -> [NSObject] {
    guard depth < 90 else { return [] }
    let children = node.responds(to: NSSelectorFromString("accessibilityChildren")) ? (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : []
    return [node] + children.flatMap { nodes($0, depth + 1) }
}
@MainActor private func name(_ node: NSObject) -> String { let label = text(node, "accessibilityLabel"); return label.isEmpty ? text(node, "accessibilityTitle") : label }
@MainActor private func labels(in view: NSView) -> [String] { nodes(view).filter { ["AXButton", "AXRadioButton", "AXCheckBox"].contains(text($0, "accessibilityRole")) }.map(name) }
/// A button, segment or checkbox with one of these labels, in the view's top-left points.
@MainActor private func frame(of wanted: [String], in view: NSView) -> CGRect? {
    guard let window = view.window else { return nil }
    let found = nodes(view).filter { wanted.contains(name($0)) && ["AXButton", "AXRadioButton", "AXCheckBox"].contains(text($0, "accessibilityRole")) }
        .compactMap { ($0.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue }.filter { $0.width > 4 && $0.height > 4 }
    guard let screen = found.first else { return nil }
    let r = view.convert(window.convertFromScreen(screen), from: nil)
    return view.isFlipped ? r : CGRect(x: r.minX, y: view.bounds.height - r.maxY, width: r.width, height: r.height)
}
