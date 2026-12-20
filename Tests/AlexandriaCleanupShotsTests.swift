import AppKit
import SwiftUI
import Foundation
import Vision

// Alexandria cleanup (Nov 23): before/after pictures of the real window (ConversationView),
// drawn offscreen on a copy of the Staging library's Silkwire Project (its 1,600 pages,
// with synthetic rooms; no provider is contacted). Written only against APIs e03818f also
// has, so the same file draws the "before" pictures there. Each picture is read back with
// OCR and checked; on e03818f the checks show what the cleanup changes.
//   front-<size>     Alexandria open on its front page (Jason's Dock mode)
//   future-<size>    the Future page open
//   memory-<size>    a saved team-memory note open
//   three-<size>     a page opened while three rooms are open (one view, or two?)
// Sizes: default 1440×900 and wide 2923×1517 (Jason's Staging window). Midnight and Parchment.
// SILKWIRE_ALEXANDRIA_FIXTURE=<workspace.json made from the library copy>
// SILKWIRE_ALEXANDRIA_SHOTS=<folder for the PNGs and ocr.txt>

@MainActor private final class CleanupShotsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-alexandria-cleanup-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Shots fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class CleanupShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct AlexandriaCleanupShotsTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let environment = ProcessInfo.processInfo.environment
        guard let fixture = environment["SILKWIRE_ALEXANDRIA_FIXTURE"] else { print("Set SILKWIRE_ALEXANDRIA_FIXTURE"); exit(2) }
        let files = FileManager.default
        let shots = environment["SILKWIRE_ALEXANDRIA_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? files.temporaryDirectory.appendingPathComponent("alexandria-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("AlexandriaCleanupShots-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        // A private copy: the fixture file itself is never opened for writing.
        try files.copyItem(at: URL(fileURLWithPath: fixture), to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in CleanupShotsTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        let pages = store.libraryPages
        let before = pages
        print("Library: \(pages.count) pages in \(store.activeProject?.name ?? "?")")
        guard let future = pages.first(where: { $0.title == "Future" }) else { throw nativeFailure("Fixture has no Future page") }
        let notes = pages.filter(ProjectMemory.isRecord).sorted { $0.createdAt > $1.createdAt }
        guard let note = notes.first else { throw nativeFailure("Fixture has no saved notes") }
        let rooms = store.conversations.filter { !$0.archived }.map(\.id)

        let defaults = SilkwireDefaults.store
        let keys = ["silo.deck.v1", "room.width.v1", "silo.width", "alexandria.mode", "alexandria.readerWidth", "alexandria.placement", "alexandria.drafts", ThemeChoice.storageKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.set(600.0, forKey: "room.width.v1"); defaults.set(600.0, forKey: "silo.width")
        defaults.set("dock", forKey: "alexandria.mode")
        defaults.removeObject(forKey: "alexandria.readerWidth"); defaults.removeObject(forKey: "alexandria.placement"); defaults.removeObject(forKey: "alexandria.drafts")
        AgentTestWorkbench.recording = true

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        struct Line { let text: String; let box: CGRect }
        /// Saves the picture and returns its OCR lines in points (origin top left).
        func capture(_ host: NSView, _ name: String) throws -> [Line] {
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return [] }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent(name + ".png"))
            guard let image = bitmap.cgImage else { return [] }
            // Read in tiles: Vision shrinks a whole 2x window capture until small text is lost.
            let scale = CGFloat(image.width) / host.bounds.width, tile = 2400, overlap = 1200
            var found: [Line] = []
            var y = 0
            while y < image.height {
                var x = 0
                while x < image.width {
                    let rect = CGRect(x: x, y: y, width: min(tile, image.width - x), height: min(tile, image.height - y))
                    if let piece = image.cropping(to: rect) {
                        let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
                        try? VNImageRequestHandler(cgImage: piece).perform([request])
                        for result in request.results ?? [] {
                            guard let text = result.topCandidates(1).first?.string else { continue }
                            let b = result.boundingBox
                            let box = CGRect(x: (rect.minX + b.minX * rect.width) / scale, y: (rect.minY + (1 - b.maxY) * rect.height) / scale, width: b.width * rect.width / scale, height: b.height * rect.height / scale)
                            // Tiles overlap by half, so every line up to 600 pt wide is read whole in some tile; keep one copy.
                            if !found.contains(where: { $0.text == text && abs($0.box.minX - box.minX) < 8 && abs($0.box.minY - box.minY) < 8 }) { found.append(Line(text: text, box: box)) }
                        }
                    }
                    x += tile - overlap
                }
                y += tile - overlap
            }
            return found.sorted { $0.box.minY == $1.box.minY ? $0.box.minX < $1.box.minX : $0.box.minY < $1.box.minY }
        }
        var ocr: [String] = []
        let idPattern = #"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}"#
        func hasID(_ lines: [Line]) -> Bool { lines.contains { $0.text.range(of: idPattern, options: .regularExpression) != nil } }
        func joined(_ lines: [Line]) -> String { lines.map(\.text).joined(separator: "\n") }

        for (mode, dark) in [("dark", true), ("light", false)] {
            defaults.set((dark ? ThemeChoice.midnight : .parchment).rawValue, forKey: ThemeChoice.storageKey)
            for (size, width, height) in [("default", 1440.0, 900.0), ("wide", 2923.0, 1517.0)] as [(String, CGFloat, CGFloat)] {
                for state in ["front", "future", "memory", "three"] {
                    if store.conversation.id != rooms[0] { _ = store.selectConversation(rooms[0]) }
                    let deck = state == "three" ? rooms : [rooms[0]]
                    defaults.set(SiloNavigator.encode(.init(openIDs: deck, focusedID: rooms[0])), forKey: "silo.deck.v1")
                    AlexandriaState.initialDrawer = .alexandria
                    let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, dark ? .dark : .light)))
                    host.frame = NSRect(x: 0, y: 0, width: width, height: height)
                    let window = CleanupShotWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.contentView = host
                    window.orderFront(nil) // parked off every screen by AgentTestOffscreen
                    for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) }
                    guard !NSApplication.shared.isActive, window.frame.maxX < 0 || window.frame.maxY < 0 else { throw nativeFailure("Shots window must stay off screen") }
                    guard let library = AgentTestWorkbench.library else { throw nativeFailure("Window not mounted") }
                    switch state {
                    case "future", "three": library.show(page: future.id)
                    case "memory": library.show(page: note.id)
                    default: library.go(.home)
                    }
                    for _ in 0..<5 { host.layoutSubtreeIfNeeded(); pump(0.3) }
                    let name = "\(state)-\(size)-\(mode)"
                    let lines = try capture(host, name)
                    let text = joined(lines)
                    ocr.append("=== \(name)\n" + text)
                    let label = "\(mode) \(size)"
                    switch state {
                    case "front":
                        let recent = lines.firstIndex { $0.text.uppercased().contains("RECENTLY EDITED") }
                        let shelves = lines.firstIndex { $0.text.uppercased().contains("SHELVES") }
                        let listed = recent.map { start in Array(lines[(start + 1)..<(shelves ?? lines.count)]) } ?? []
                        check(recent != nil, "\(label) front page: Recently edited is shown")
                        check(!listed.contains { $0.text.contains("Memory /") || $0.text.contains("Memory index") || $0.text.contains("Recent briefing") }, "\(label) front page: Recently edited lists no team-memory note")
                        check(!text.contains("Memory / Handoffs") && !text.contains("Memory / Knowledge") && !hasID(lines), "\(label) front page: no memory-note IDs or 'Memory / Handoffs' titles anywhere")
                        check(text.contains("Team memory"), "\(label) front page: memory notes have their own Team memory shelf")
                    case "future":
                        check(text.contains("North Stars"), "\(label) Future: the page is open")
                        check(!text.contains("future-id") && !text.contains("<!--"), "\(label) Future: no future-id lines are drawn")
                        check(!text.contains("[ ]") && !text.contains("[x]") && !text.contains("[]"), "\(label) Future: no '[ ]' text; task items draw as checkboxes")
                        check(text.contains("On this page"), "\(label) Future: the rail offers On this page")
                        // Whole, never cut off: it may wrap onto two lines.
                        let whole = text.contains("Rooms that work for building! (not just chat)") || (text.contains("Rooms that work for building! (not") && text.contains("just chat)"))
                        check(whole, "\(label) Future: a long heading is shown whole")
                        // Line length: body lines stay within the measure however wide the window.
                        let body = lines.filter { $0.text.count > 60 && $0.box.minY > 160 }
                        let widest = body.map { $0.box.width }.max() ?? 0
                        print("    \(label) Future: widest body line \(Int(widest)) pt over \(body.count) lines")
                        check(widest > 0 && widest <= DocumentTypography.measure(17) + 24, "\(label) Future: lines stay at a reading measure (widest \(Int(widest)) pt)")
                    case "memory":
                        check(!text.contains("Memory / Handoffs") && !text.contains("Memory / Knowledge"), "\(label) saved note: its title is words, not 'Memory / Handoffs / … / <ID>'")
                        check(!hasID(lines), "\(label) saved note: no page, room or request ID in reading view")
                        check(text.contains("Board-inspired") || text.contains("Vercel"), "\(label) saved note: the note's words are shown")
                    default:
                        // The Welcome panel's heading can wrap ("Welcome to" / "Alexandria"); its list label cannot.
                        let welcome = text.contains("Welcome to") || text.uppercased().contains("RECENTLY EDITED")
                        check(text.contains("North Stars") && !welcome, "\(label) three rooms: opening a page leaves one Alexandria view (no Welcome panel beside it)")
                    }
                    window.orderOut(nil); window.contentView = nil; window.close()
                    pump(0.2)
                }
            }
        }
        AlexandriaState.initialDrawer = nil
        check(store.libraryPages == before, "drawing Alexandria never changes a page (titles, bodies, History)")
        try ocr.joined(separator: "\n\n").appending("\n").write(to: shots.appendingPathComponent("ocr.txt"), atomically: true, encoding: .utf8)
        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { print("\(failures) FAILED"); exit(1) }
        exit(0)
    }
}
