import AppKit
import Foundation
import SwiftUI

// Polish 2 (Jason, Nov 30): before/after pictures of Settings › About you and Settings › General,
// at the same window size, in Midnight and Parchment, with a synthetic demo profile (never Jason's
// text). Written only against APIs polish-1 (c3ff31d) also has, so the same file draws the "before"
// pictures there. Synthetic library; no provider is contacted; every window is parked off screen by
// AgentTestOffscreen and drawn from its own views (nothing on the real screen is captured).
//
// Pictures, per theme (window 1184 × 794 unless noted):
//   aboutYou           About you, top of the page
//   aboutYou-story     About you scrolled to "Your story" (the long Background answer)
//   aboutYou-editing   the same, with the long Background answer being edited
//   aboutYou-full      the whole page, 1184 wide × 3200 tall, to compare spacing end to end
//   general            General, top of the page
// Where they go: SILKWIRE_POLISH_SHOTS=<folder>; else, in a sealed run (SILKWIRE_SOURCE_CHECKOUT
// set), <checkout>/output/polish-2-shots; else a temporary folder that is removed afterwards.

@MainActor private final class PolishTwoShotsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-polish2-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Shots fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class PolishTwoShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// The synthetic demo profile both suites use: a made-up person, one long answer.
enum PolishTwoDemoProfile {
    static var profile: UserProfile {
        var p = UserProfile()
        p.preferredName = "Robin"
        p.about = "I run a small bike repair co-op and I'm learning to build the app our members use to book repairs."
        p.background = String(repeating: "Before the co-op I spent nine years as a ship's navigator, so I like plans with clear waypoints, written checklists and a short note on what changed since the last watch. ", count: 5)
        p.roles = "Co-op coordinator, part-time mechanic and the person who answers the booking inbox."
        p.industryExperience = "Bike repair, small-crew scheduling and volunteer rotas."
        p.goals = "Ship the booking app before spring so members can pick a repair slot without a phone call."
        p.timezone = "Central Time"
        p.shareIntroduction = true; p.shareStory = true
        return p
    }
}

@main struct PolishTwoShotsTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let environment = ProcessInfo.processInfo.environment
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        // A steady text caret, so a blink can't make two runs' pictures differ.
        arguments["NSTextInsertionPointBlinkPeriodOn"] = 1_000_000; arguments["NSTextInsertionPointBlinkPeriodOff"] = 0
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)

        let files = FileManager.default
        let keep: String? = environment["SILKWIRE_POLISH_SHOTS"] ?? environment["SILKWIRE_SOURCE_CHECKOUT"].map { $0 + "/output/polish-2-shots" }
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("polish2-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? files.removeItem(at: shots) } }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("PolishTwoShots-" + UUID().uuidString)
        let root = base.appendingPathComponent("Library")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        SetupModel.shared.reload()
        try AgentBriefing.save(PolishTwoDemoProfile.profile)
        check(AgentBriefing.loadProfileForEditing().preferredName == "Robin", "the synthetic demo profile is saved in the synthetic library")

        var project = Project(); project.name = "Booking app"; project.participants = ["claude", "codex"]; project.autoPlaceholder = false
        var room = Conversation(); room.projectID = project.id; room.title = "Collaboration"
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.backgroundRoom = false
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in PolishTwoShotsTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        UnifiedSettingsView.revisionForScreenshots = "polish2"

        let defaults = SilkwireDefaults.store
        let savedTheme = defaults.object(forKey: ThemeChoice.storageKey)
        defer { defaults.set(savedTheme, forKey: ThemeChoice.storageKey) }

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is PolishTwoShotWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        /// The whole window (title bar included), at 2x, flattened onto the window's own background.
        func capture(_ window: NSWindow, _ name: String) -> Bool {
            guard let frameView = window.contentView?.superview else { return false }
            frameView.layoutSubtreeIfNeeded(); frameView.display()
            guard let bitmap = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return false }
            frameView.cacheDisplay(in: frameView.bounds, to: bitmap)
            guard let image = bitmap.cgImage else { return false }
            let width = image.width, height = image.height
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            var background = NSColor.windowBackgroundColor.cgColor
            window.effectiveAppearance.performAsCurrentDrawingAppearance { background = (window.backgroundColor ?? .windowBackgroundColor).usingColorSpace(.sRGB)?.cgColor ?? background }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let flat = context.makeImage(), let png = NSBitmapImageRep(cgImage: flat).representation(using: .png, properties: [:]) else { return false }
            do { try png.write(to: shots.appendingPathComponent(name + ".png")); return true } catch { return false }
        }
        func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
            ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
        }
        /// The long-answer boxes (editable text views), top to bottom.
        func answerBoxes(_ host: NSView) -> [NSTextView] {
            views(NSTextView.self, in: host).filter { $0.isEditable && $0.enclosingScrollView != nil }
                .sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
        }

        let themes: [(name: String, choice: ThemeChoice, appearance: NSAppearance.Name)] = [("midnight", .midnight, .darkAqua), ("parchment", .parchment, .aqua)]
        var taken: [String] = []
        for theme in themes {
            let appearance = NSAppearance(named: theme.appearance)
            defaults.set(theme.choice.rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = appearance
            pump(0.8)
            let shotsList: [(name: String, section: AppSettingsSection, height: CGFloat)] = [
                ("aboutYou", .aboutYou, 794), ("aboutYou-story", .aboutYou, 794), ("aboutYou-editing", .aboutYou, 794),
                ("aboutYou-full", .aboutYou, 3200), ("general", .general, 794)]
            for shot in shotsList {
                SettingsNavigation.shared.show(shot.section, teammate: "all")
                let size = NSSize(width: 1184, height: shot.height)
                let host = NSHostingView(rootView: UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: size))
                host.appearance = appearance
                host.frame = NSRect(origin: .zero, size: size)
                let window = PolishTwoShotWindow(contentRect: host.bounds, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.appearance = appearance
                window.contentView = host
                window.orderFront(nil)
                pump(0.3); NSApplication.shared.appearance = appearance
                for _ in 0..<6 { host.layoutSubtreeIfNeeded(); pump(0.3) }
                if shot.name != "aboutYou" && shot.name != "aboutYou-full" && shot.section == .aboutYou {
                    // Scroll the long Background answer (the first box under "Your story") near the top.
                    let boxes = answerBoxes(host)
                    check(boxes.count >= 2, "\(theme.name) \(shot.name): the long-answer boxes are on the page (\(boxes.count))")
                    if boxes.count >= 2, let scroll = views(NSScrollView.self, in: host).filter({ !($0.documentView is NSTextView) }).max(by: { $0.frame.height < $1.frame.height }),
                       let document = scroll.documentView {
                        let box = boxes[1].enclosingScrollView ?? boxes[1]
                        let inDocument = box.convert(box.bounds, to: document)
                        let y = document.isFlipped ? max(0, inDocument.minY - 170) : max(0, inDocument.maxY + 170 - scroll.contentView.bounds.height)
                        scroll.contentView.scroll(to: NSPoint(x: 0, y: y)); scroll.reflectScrolledClipView(scroll.contentView)
                        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); pump(0.2) }
                        if shot.name == "aboutYou-editing" {
                            check(window.makeFirstResponder(boxes[1]), "\(theme.name) \(shot.name): the Background answer takes the keyboard")
                            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.25) }
                        }
                    }
                }
                let name = "\(theme.name)-settings-\(shot.name)"
                check(capture(window, name), "picture \(name)")
                taken.append(name)
                window.makeFirstResponder(nil)
                window.orderOut(nil); window.contentView = nil; window.close()
                pump(0.2)
            }
        }
        NSApplication.shared.appearance = nil
        check(AgentBriefing.loadProfileForEditing() == PolishTwoDemoProfile.profile, "drawing the pages changed nothing in the profile")
        try (taken.joined(separator: "\n") + "\n").write(to: shots.appendingPathComponent("pictures.txt"), atomically: true, encoding: .utf8)
        print("Pictures in \(shots.path): \(taken.count)")
        print("PolishTwoShotsTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
