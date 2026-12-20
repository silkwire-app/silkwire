import AppKit
import Foundation
import SwiftUI

// Polish 2 (Jason, Nov 30): Settings breathing room. Drives the real UnifiedSettingsView in an
// off-screen window over a synthetic library and a synthetic demo profile (never Jason's text).
// Checks the parts that are behaviour-shaped, not just looks:
//   - every long-answer box starts at the same compact height, a long answer included;
//   - only the box being edited opens up, to a fixed height (it scrolls inside past that), and it
//     closes again when editing ends; the box below moves down by exactly the difference;
//   - typing in a box still saves the profile (no behaviour change);
//   - the one-line boxes (Preferred name) start at the same left edge as the long boxes and stay
//     short; the page lays out like Teammates (card pages, not a Form) except Permissions;
//   - Settings search still finds every page.

@MainActor private final class PolishTwoTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-polish2-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class PolishTwoWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct PolishTwoTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)

        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("PolishTwo-" + UUID().uuidString)
        let root = base.appendingPathComponent("Library")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        SetupModel.shared.reload()
        var demo = UserProfile()
        demo.preferredName = "Robin"
        demo.about = "I run a small bike repair co-op and I'm learning to build the app our members use to book repairs."
        demo.background = String(repeating: "Before the co-op I spent nine years as a ship's navigator, so I like plans with clear waypoints, written checklists and a short note on what changed since the last watch. ", count: 5)
        demo.roles = "Co-op coordinator, part-time mechanic and the person who answers the booking inbox."
        demo.shareIntroduction = true; demo.shareStory = true
        try AgentBriefing.save(demo)

        var project = Project(); project.name = "Booking app"; project.participants = ["claude", "codex"]; project.autoPlaceholder = false
        var room = Conversation(); room.projectID = project.id; room.title = "Collaboration"
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.backgroundRoom = false
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in PolishTwoTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        let defaults = SilkwireDefaults.store
        let savedTheme = defaults.object(forKey: ThemeChoice.storageKey)
        defer { defaults.set(savedTheme, forKey: ThemeChoice.storageKey) }
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is PolishTwoWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
            ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
        }
        func mount(_ section: AppSettingsSection, height: CGFloat = 794) -> (PolishTwoWindow, NSView) {
            SettingsNavigation.shared.show(section, teammate: "all")
            let size = NSSize(width: 1184, height: height)
            let host = NSHostingView(rootView: UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: size))
            host.frame = NSRect(origin: .zero, size: size)
            let window = PolishTwoWindow(contentRect: host.bounds, styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            for _ in 0..<6 { host.layoutSubtreeIfNeeded(); pump(0.25) }
            return (window, host)
        }
        func unmount(_ window: NSWindow) { window.makeFirstResponder(nil); window.orderOut(nil); window.contentView = nil; window.close(); pump(0.2) }
        /// Window-space frame of a long-answer box, top to bottom: its text scroll view plus the
        /// padding the box draws around it (AboutYou fieldRow: 5 pt each side, 6 pt top and bottom).
        /// The first sealed run (Polish 4) measured the bare scroll view, 12 pt short of the box.
        func boxes(_ host: NSView) -> [NSRect] {
            views(NSTextView.self, in: host).filter { $0.isEditable && $0.enclosingScrollView != nil }
                .map { ($0.enclosingScrollView ?? $0).convert(($0.enclosingScrollView ?? $0).bounds, to: nil).insetBy(dx: -5, dy: -6) }
                .sorted { $0.maxY > $1.maxY }
        }
        func textViews(_ host: NSView) -> [NSTextView] {
            views(NSTextView.self, in: host).filter { $0.isEditable && $0.enclosingScrollView != nil }
                .sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
        }

        // MARK: Search and layout kind
        for section in AppSettingsSection.allCases {
            check(AppSettingsSection.matching(section.title).contains(section), "search \u{201C}\(section.title)\u{201D} finds \(section.title)")
        }

        // MARK: About you boxes
        let longFields = UserProfile.groups.flatMap(\.fields).filter { $0.limit > 80 }
        let compact = AboutYouSettingsView.answerHeight, open = AboutYouSettingsView.answerEditingHeight
        check(compact >= 56 && compact <= 80 && open >= compact * 2.5 && open <= 240, "a box is about three lines (\(Int(compact)) pt) and opens to about ten (\(Int(open)) pt) while being edited")
        let (window, host) = mount(.aboutYou, height: 3400)
        var frames = boxes(host)
        check(frames.count == longFields.count, "every long answer has one box (\(frames.count) of \(longFields.count))")
        let heights = frames.map { $0.height.rounded() }
        check(Set(heights).count == 1 && abs((heights.first ?? 0) - compact) <= 1,
              "every box starts at the same compact height, the 800-character Background included (\(heights.map { Int($0) }))")
        let fields = views(NSTextField.self, in: host).filter { $0.isEditable && !($0 is NSSearchField) && $0.convert($0.bounds, to: nil).minX > 260 }
            .sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
        if let name = fields.first, let firstBox = frames.first {
            let frame = name.convert(name.bounds, to: nil)
            check(abs(frame.minX - firstBox.minX) <= 2, "Preferred name's box starts at the same left edge as the long answers (x \(Int(frame.minX)) and \(Int(firstBox.minX)))")
            check(frame.width <= SettingsPageMetrics.shortFieldWidth + 1 && frame.width >= 200, "Preferred name's box is short, not the full row (\(Int(frame.width)) pt)")
            check(name.stringValue == "Robin", "Preferred name shows the saved name")
        } else { check(false, "Preferred name's box is on the page") }

        // Edit the Background answer (the second box): only it opens; the next box moves by the difference.
        let editors = textViews(host)
        if editors.count >= 3 {
            let before = boxes(host)
            check(window.makeFirstResponder(editors[1]), "the Background box takes the keyboard")
            for _ in 0..<6 { host.layoutSubtreeIfNeeded(); pump(0.2) }
            let during = boxes(host)
            check(abs(during[1].height - open) <= 1, "the box being edited opens to \(Int(open)) pt (\(Int(during[1].height)))")
            check(during.enumerated().allSatisfy { $0.offset == 1 || abs($0.element.height - compact) <= 1 }, "every other box stays compact")
            let moved = before[2].minY - during[2].minY
            check(abs(moved - (open - compact)) <= 1.5, "the next box moves down by exactly the difference (\(Int(moved)) pt), nothing else shifts")
            check(abs(during[0].minY - before[0].minY) <= 0.5, "boxes above don't move")
            // Even a full box stays at the editing height and scrolls inside.
            // One note per line, so the text is far taller than the box at any page width (as one
            // paragraph it fit the wide box without scrolling).
            let full = String(repeating: "Waypoint, checklist, watch note.\n", count: 30)
            editors[1].selectAll(nil); editors[1].insertText(full, replacementRange: editors[1].selectedRange())
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.2) }
            let filled = boxes(host)
            check(abs(filled[1].height - open) <= 1 && (editors[1].frame.height > filled[1].height - 12), "a long answer scrolls inside the box; the box doesn't grow (\(Int(filled[1].height)) pt, text \(Int(editors[1].frame.height)) pt)")
            pump(1.0)
            let saved = AgentBriefing.loadProfileForEditing()
            check(saved.background == ContextBudget.clipUTF16(full, to: 1000) || saved.background == full, "typing in the box still saves the profile (\(saved.background.count) characters)")
            check(saved.preferredName == "Robin" && saved.roles == demo.roles, "the other answers are unchanged")
            window.makeFirstResponder(nil)
            for _ in 0..<6 { host.layoutSubtreeIfNeeded(); pump(0.2) }
            let after = boxes(host)
            check(after.allSatisfy { abs($0.height - compact) <= 1 }, "when editing ends the box closes to the compact height")
        } else { check(false, "at least three long-answer boxes found (\(editors.count))") }
        unmount(window)
        frames = []

        // MARK: Card pages: no grouped Form except Permissions; Teammates untouched.
        for section in AppSettingsSection.allCases {
            let (window, host) = mount(section)
            // A grouped Form is a table (NSTableView) in AppKit; a card page is a plain scroll view.
            let tables = views(NSTableView.self, in: host).filter { $0.convert($0.bounds, to: nil).minX > 200 }
            if section == .permissions {
                // On macOS 27 a grouped Form draws without an NSTableView (seen in the Polish 4 sealed
                // run), so the page builder itself is read: Permissions' branch is the grouped Form.
                let checkout = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SILKWIRE_SOURCE_CHECKOUT"] ?? FileManager.default.currentDirectoryPath, isDirectory: true)
                let settings = (try? String(contentsOf: checkout.appendingPathComponent("Sources/Silkwire/MemorySettings.swift"), encoding: .utf8)) ?? ""
                let branch = settings.components(separatedBy: "case .permissions:\n            // Permissions keeps its grouped Form").dropFirst().first?.components(separatedBy: "default:").first ?? ""
                check(!tables.isEmpty || branch.contains("Form { content(section) }.formStyle(.grouped)"), "Permissions keeps its grouped Form (another builder owns its controls)")
            } else {
                check(tables.isEmpty, "\(section.title) is laid out as cards, like Teammates (no grouped Form)")
            }
            unmount(window)
        }

        NSApplication.shared.appearance = nil
        print("PolishTwoTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
