import AppKit
import SwiftUI
import Foundation
import Vision

// Alexandria cleanup (Nov 23): what Alexandria shows, checked on a copy of the Staging
// library's Silkwire Project (1,600 pages, 1,593 saved notes) with synthetic rooms. Pages
// keep their storage: same IDs, titles, bodies, links and History. The window is drawn
// offscreen (ConversationView); no provider is contacted.
// SILKWIRE_ALEXANDRIA_FIXTURE=<workspace.json made from the library copy>
// SILKWIRE_ALEXANDRIA_CLEANUP_SHOTS=<folder> keeps the pictures this suite draws.

@MainActor private final class CleanupTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-alexandria-cleanup-tests-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class CleanupWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct AlexandriaCleanupTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let environment = ProcessInfo.processInfo.environment
        guard let fixture = environment["SILKWIRE_ALEXANDRIA_FIXTURE"] else { print("Set SILKWIRE_ALEXANDRIA_FIXTURE"); exit(2) }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("AlexandriaCleanup-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.copyItem(at: URL(fileURLWithPath: fixture), to: root.appendingPathComponent("workspace.json"))
        let keep = environment["SILKWIRE_ALEXANDRIA_CLEANUP_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let keep { try files.createDirectory(at: keep, withIntermediateDirectories: true) }
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in CleanupTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        let idPattern = #"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#
        func hasID(_ text: String) -> Bool { text.range(of: idPattern, options: .regularExpression) != nil }
        /// What a reader sees of Markdown text: link targets are not drawn.
        func drawn(_ markdown: String) -> String { markdown.replacingOccurrences(of: #"\]\([^)]*\)"#, with: "]", options: .regularExpression) }

        let pages = store.libraryPages
        let records = pages.filter(ProjectMemory.isRecord)
        let memory = pages.filter(Alexandria.isTeamMemory)
        print("Library: \(pages.count) pages, \(records.count) saved notes, \(memory.count) team-memory pages")
        check(pages.count == 1600 && records.count == 1593, "the copy holds the Staging Project's 1,600 pages and 1,593 saved notes")
        guard let future = pages.first(where: { $0.title == "Future" }), let note = records.max(by: { $0.createdAt < $1.createdAt }) else { throw nativeFailure("fixture is missing Future or notes") }

        // MARK: 1. Team memory shelf
        let recent = Alexandria.recentlyEdited(pages, limit: 5)
        check(recent.count == 5 && !recent.contains(where: Alexandria.isTeamMemory), "Recently edited lists five pages and no team-memory note")
        check(Alexandria.recentlyEdited(pages, limit: pages.count).count == pages.count - memory.count, "the front page's list leaves out exactly the team-memory pages")
        let shared = Alexandria.shelfPages(pages, in: .shared)
        check(shared.count == 5 && shared.allSatisfy { !Alexandria.isTeamMemory($0) }, "the Shared shelf lists its 5 own pages (Future and the daily pages), not 1,600")
        check(Alexandria.teamMemoryPages(pages).count == memory.count && Alexandria.teamMemoryPages(pages).prefix(2).allSatisfy(ProjectMemory.isBriefing), "the Team memory shelf holds every memory page, briefings first")
        check(memory.allSatisfy { $0.section == LibrarySection.shared.rawValue }, "storage is unchanged: every note is still saved on the Shared section")

        // MARK: 2. Readable titles, IDs out of reading view
        let titles = records.map(Alexandria.displayTitle)
        check(titles.allSatisfy { !$0.isEmpty && !$0.hasPrefix("Memory /") && !hasID($0) && $0.count <= 65 }, "all 1,593 notes show a title of words: never an ID, never 'Memory / …', at most 65 characters")
        print("    e.g. “\(Alexandria.displayTitle(note))” for \(note.title)")
        check(Alexandria.displayTitle(note).hasPrefix("Claude carded four Vercel"), "a note's title is its first few words (the 'Nov 23:' lead-in goes to the date)")
        let shownNote = AlexandriaPresentation.make(note, pages: pages)
        check(!hasID(shownNote.body) && !shownNote.body.contains("Room:") && !shownNote.body.contains("Request:"), "a note's reading view has no page, room or request ID")
        check(["Room", "Request", "Page ID", "Author", "Recorded"].allSatisfy { key in shownNote.details.contains { $0.key == key } }, "IDs and who-saved-when stay in the note's Details")
        for briefing in pages.filter(ProjectMemory.isBriefing) {
            let shown = AlexandriaPresentation.make(briefing, pages: pages)
            check(!hasID(drawn(shown.body)) && !drawn(shown.body).contains("Memory / Handoffs"), "\(Alexandria.displayTitle(briefing)): notes are listed by readable title with links, no IDs drawn")
        }

        // MARK: 3. Search finds a note by its words
        let hits = Alexandria.search(pages, query: "Vercel Board-inspired")
        check(hits.first?.pageID == note.id && hits.first?.shelf == Alexandria.teamMemoryShelf && !(hits.first?.title.contains("Memory /") ?? true), "search finds the newest note by a phrase from its text, shown by its title on Team memory")
        let older = records.sorted { $0.createdAt < $1.createdAt }[records.count / 3]
        let words = Alexandria.memoryText(older).split(separator: " ").dropFirst(3).prefix(5).joined(separator: " ")
        check(Alexandria.search(pages, query: words, limit: 50).contains { $0.pageID == older.id }, "search finds an older note by five words from its text (“\(words)”)")

        // MARK: 4. Hidden markup and checkboxes on Future
        let futureShown = AlexandriaPresentation.make(future, pages: pages)
        let blocks = MessageMarkdown.documentBlocks(futureShown.body)
        check(future.body.contains("<!-- future-id:"), "the saved Future page still carries its future-id markers (storage unchanged)")
        check(!blocks.contains { $0.text.contains("future-id") || $0.text.contains("<!--") || $0.text.contains("<!—") }, "Future draws no future-id line")
        let outline = AlexandriaReading.outline(futureShown.body)
        let numbered = future.body.components(separatedBy: "\n").filter { $0.range(of: #"^## \d+\. \[[ xX]\] "#, options: .regularExpression) != nil }.count
        check(outline.contains { $0.text == "North Stars" } && outline.filter { $0.checked != nil }.count == numbered && numbered > 3, "On this page lists North Stars and all \(numbered) numbered items, each with its checkbox")
        check(!blocks.contains { $0.kind == "heading" && MarkdownBlock.headingParts($0.text).text.hasPrefix("[") }, "no heading draws '[ ]' as text")
        let tasks = MarkdownBlock.parse("- [ ] to do\n- [x] done\n<!— future-id:ABC —>\n<!--\nhidden\n-->\nshown", document: true)
        check(tasks.map(\.checked) == [false, true, nil] && tasks.last?.text == "shown", "'- [ ]' and '- [x]' become checkboxes; single- and multi-line comments are hidden")
        check(MarkdownBlock.parse("- [ ] chat keeps its text\n<!-- x -->").map(\.text) == ["[ ] chat keeps its text", "<!-- x -->"], "chat messages render exactly as before")

        // MARK: 5. Old links open the same note, History intact
        // Give the note History in this copy: one edit, then follow links written before the cleanup.
        let edited = store.saveLibraryPage(id: note.id, section: note.section, title: note.title, body: note.body + "\nA later line added in the test copy.", baseRevision: note.revision)
        guard case .saved(let afterEdit) = edited else { throw nativeFailure("could not edit the note in the copy") }
        check(afterEdit.title == note.title && afterEdit.history.count == 1, "the note keeps its stored title, and the edit is in History")
        let suite = "Silkwire.AlexandriaCleanupTests." + UUID().uuidString
        let isolated = IsolatedDefaults(suiteName: suite)!
        defer { isolated.removePersistentDomain(forName: suite) }
        for (kind, link) in [("ID link", Alexandria.pageLink(id: note.id)), ("old title link", Alexandria.pageLink(note.title))] {
            let state = AlexandriaState(defaults: isolated)
            check(state.open(link: URL(string: link)!, pages: store.libraryPages) && state.screen == .page(note.id) && state.reading, "an old \(kind) to the note opens that same note")
            let page = store.libraryPages.first { $0.id == note.id }
            check(page?.history.count == 1 && page?.revision == note.revision + 1 && page?.history.first?.body == note.body, "\(kind): its History is intact (version \(note.revision) kept)")
        }

        // MARK: Rendered window
        let defaults = SilkwireDefaults.store
        let keys = ["silo.deck.v1", "room.width.v1", "silo.width", "alexandria.mode", "alexandria.readerWidth", "alexandria.placement", "alexandria.drafts", ThemeChoice.storageKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.set(600.0, forKey: "room.width.v1"); defaults.set(600.0, forKey: "silo.width")
        defaults.removeObject(forKey: "alexandria.readerWidth"); defaults.removeObject(forKey: "alexandria.placement"); defaults.removeObject(forKey: "alexandria.drafts")
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        AgentTestWorkbench.recording = true
        let rooms = store.conversations.filter { !$0.archived }.map(\.id)
        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        struct Line { let text: String; let box: CGRect }
        func ocr(_ host: NSView, _ name: String) throws -> [Line] {
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return [] }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let keep { try bitmap.representation(using: .png, properties: [:])?.write(to: keep.appendingPathComponent(name + ".png")) }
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
        func mount(width: CGFloat, height: CGFloat, deck: [UUID], mode: String) -> (NSWindow, NSView, AlexandriaState)? {
            if store.conversation.id != rooms[0] { _ = store.selectConversation(rooms[0]) }
            defaults.set(SiloNavigator.encode(.init(openIDs: deck, focusedID: rooms[0])), forKey: "silo.deck.v1")
            defaults.set(mode, forKey: "alexandria.mode")
            AlexandriaState.initialDrawer = .alexandria
            let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = CleanupWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            window.orderFront(nil)
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) }
            guard !NSApplication.shared.isActive, window.frame.maxX < 0 || window.frame.maxY < 0, let library = AgentTestWorkbench.library else { return nil }
            return (window, host, library)
        }
        func unmount(_ window: NSWindow) { window.orderOut(nil); window.contentView = nil; window.close(); AlexandriaState.initialDrawer = nil; pump(0.3) }
        func views() -> [AlexandriaSurface] { Array(AlexandriaPanel.mounted.values) }

        // MARK: 6. Exactly one Alexandria view
        // Panels 1 (Nov 24): Alexandria opens one way, as a drawer; a saved Peek/Dock/Drawer/Below
        // choice is dropped quietly. The library and its pages share the one drawer.
        for (mode, deck, width, height) in [("drawer", [rooms[0]], 1440.0, 900.0), ("dock", [rooms[0]], 1440.0, 900.0), ("dock", rooms, 2923.0, 1517.0), ("below", rooms, 2923.0, 1517.0), ("peek", [rooms[0]], 2923.0, 1517.0)] as [(String, [UUID], CGFloat, CGFloat)] {
            guard let mounted = mount(width: width, height: height, deck: deck, mode: mode) else { throw nativeFailure("window not mounted") }
            let (window, host, library) = mounted
            let label = "saved \(mode), \(deck.count) room\(deck.count == 1 ? "" : "s"), \(Int(width)) pt"
            check(views() == [.reader] && defaults.object(forKey: "alexandria.mode") == nil, "\(label): opens as the one drawer view (\(views().count) on screen); the old choice is dropped")
            library.show(page: future.id)
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) }
            check(views() == [.reader], "\(label): opening a page leaves exactly one view (\(views().map { "\($0)" }.joined(separator: ", ")))")
            let text = try ocr(host, "one-view-\(mode)-\(deck.count)").map(\.text).joined(separator: "\n")
            check(!text.contains("Welcome to") && !text.uppercased().contains("RECENTLY EDITED") && text.contains("North Stars"), "\(label): the page shows, and no Welcome panel beside it")
            library.closeReader()
            for _ in 0..<3 { host.layoutSubtreeIfNeeded(); pump(0.3) }
            unmount(window)
        }

        // MARK: 7. Leaving a page and coming back keeps the reading position
        guard let mounted = mount(width: 2923, height: 1517, deck: [rooms[0]], mode: "dock") else { throw nativeFailure("window not mounted") }
        let (window, host, library) = mounted
        guard let target = outline.first(where: { $0.text.contains("MacBook over Tailscale") }) ?? outline.dropFirst(4).first else { throw nativeFailure("Future has too few headings") }
        library.show(page: future.id)
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) }
        library.jump = AlexandriaHeading.anchor(target.id)
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) }
        /// The article's own heading (larger than the rail's copy of it), and where it sits.
        func headingTop(_ name: String) throws -> CGFloat? {
            try ocr(host, name).filter { $0.text.contains(target.text.prefix(18)) && $0.box.height > 19 }.map(\.box.minY).min()
        }
        let firstTop = try headingTop("position-1-drawer")
        let anchor = library.readingAnchor[future.id]
        print("    target “\(target.text)”: top \(firstTop.map { "\(Int($0))" } ?? "not visible") pt, anchor \(anchor ?? "none")")
        check(firstTop.map { $0 < 400 } ?? false, "“On this page” jumps to “\(target.text)”, now near the top")
        library.setDrawer(.alexandria, open: false)
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); pump(0.3) }
        library.show(page: future.id)
        for _ in 0..<5 { host.layoutSubtreeIfNeeded(); pump(0.3) }
        let backTop = try headingTop("position-2-reopened")
        check(views() == [.reader] && backTop.map { $0 < 400 } ?? false && library.readingAnchor[future.id] == anchor, "closed and reopened: still at “\(target.text)” (top \(backTop.map { "\(Int($0))" } ?? "not visible") pt)")
        // An old link opens the edited note in the reader, with History available.
        library.closeReader(); pump(0.3)
        _ = library.open(link: URL(string: Alexandria.pageLink(note.title))!, pages: store.libraryPages)
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) }
        let opened = try ocr(host, "old-link-note").map(\.text).joined(separator: "\n")
        check(opened.contains("Claude carded four") && opened.contains("History") && !opened.contains("Memory / Handoffs") && !hasID(opened), "the old link draws the same note by its words, with History, and no IDs")
        unmount(window)

        check(store.libraryPages.filter { $0.id != note.id } == pages.filter { $0.id != note.id }, "nothing but the test's own edit changed a page")
        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { print("\(failures) FAILED"); exit(1) }
        exit(0)
    }
}
