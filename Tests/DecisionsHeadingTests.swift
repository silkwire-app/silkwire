import Foundation

// memory-part1 fix-1, item 3: a corrected or outdated note must never come back through a heading,
// on the designated decisions page or in an ordinary page's passage. Uses only API that exists at
// 28eeb406, so the same checks show the failure there. Synthetic pages and disposable libraries only.

@main struct DecisionsHeadingTests {
    @MainActor static func main() throws {
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; print((ok ? "PASS " : "FAIL ") + label); if !ok { failures += 1 } }
        let now = Date()
        func page(_ title: String, _ body: String) -> LibraryPage {
            var pages: [LibraryPage] = []
            _ = Alexandria.save(&pages, id: UUID(), section: LibrarySection.shared.rawValue, title: title, body: body, author: "Jason", baseRevision: nil, now: now)
            return pages[0]
        }
        // The note's words, then the same words as a heading over entries that still match.
        let grayscale = "Welcome card logos are grayscale until the brand review."
        let corrected = DailyPage.Obsolete(text: grayscale, replacement: "Welcome card logos are in full color (brand review done).")
        let squares = "Ambulance map units are blue squares."
        let outdated = DailyPage.Obsolete(text: squares, replacement: nil)
        // A long line right above the heading, so the passage window stops at the heading: the
        // heading inserted over it is then this one (else an earlier heading hides the path).
        let filler = (1...3).map { "- Routine line \($0) about spacing and margins: " + String(repeating: "padding stays even on every side of the card, ", count: 16) }.joined(separator: "\n")

        // MARK: The designated decisions page (DecisionsRecall briefing)
        let decisionsBody = "# Settled decisions\n\n## Welcome card logos are grayscale until the brand review\n- Logo row sits under the headline, 32 pt tall.\n\n## Ambulance map units are blue squares\n- Unit numbers show inside each map marker.\n"
        let decisionsPage = page("Settled decisions", decisionsBody)
        let logoBriefing = MemoryCapsule.select(notes: [], pinned: [], recalled: [],
                                                decisions: DecisionsPage.briefing(decisionsPage, query: "welcome card logo row", obsolete: [corrected])).text
        check(logoBriefing.contains("Logo row sits under the headline") && !logoBriefing.contains("grayscale until the brand review"),
              "decisions page: a corrected note's words in a heading never come back over a matching entry")
        let mapBriefing = MemoryCapsule.select(notes: [], pinned: [], recalled: [],
                                               decisions: DecisionsPage.briefing(decisionsPage, query: "ambulance map unit markers", obsolete: [outdated])).text
        check(mapBriefing.contains("Unit numbers show inside each map marker") && !mapBriefing.contains("blue squares"),
              "decisions page: an outdated note's words in a heading never come back over a matching entry")

        // MARK: An ordinary page (Recall passage)
        let notes = page("Logo row notes", "# Logo row notes\n\nWorking notes, not decisions.\n\n" + filler + "\n## Welcome card logos are grayscale until the brand review\n- Company logo row height: 32 pt, logos 16 pt apart.\n- Company logos load from the app bundle, never the network.\n")
        let logoPassage = Recall.pages([notes], query: "company logo row height", obsolete: [corrected]).first?.passage ?? ""
        check(logoPassage.contains("Company logo row height") && !logoPassage.contains("grayscale until the brand review"),
              "ordinary page: a corrected note's words in the heading above the match never come back")
        let map = page("Map screen notes", "# Map screen notes\n\nIdeas from the sketch.\n\n" + filler + "\n## Ambulance map units are blue squares\n- Unit numbers show inside each map marker.\n- Markers pulse when a unit changes status.\n")
        let mapPassage = Recall.pages([map], query: "ambulance map unit markers pulse", obsolete: [outdated]).first?.passage ?? ""
        check(mapPassage.contains("Markers pulse when a unit changes status") && !mapPassage.contains("blue squares"),
              "ordinary page: an outdated note's words in the heading above the match never come back")
        // A heading that doesn't repeat anything still frames the passage.
        let plain = Recall.pages([notes], query: "company logo row height", obsolete: []).first?.passage ?? ""
        check(plain.contains("## Welcome card logos are grayscale until the brand review"), "control: with nothing corrected, the heading still frames the passage")

        // MARK: Through the store: Settings › Memory's correction and Mark outdated, then any briefing
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("DecisionsHeading-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let grayNote = MemoryNote(kind: "decision", text: grayscale, author: "Claude", createdAt: now.addingTimeInterval(-86_400))
        let squareNote = MemoryNote(kind: "decision", text: squares, author: "Claude", createdAt: now.addingTimeInterval(-80_000))
        var project = Project(); project.name = "Synthetic"; project.participants = ["claude"]
        project.memory = [grayNote, squareNote]
        project.library = try ProjectMemory.updatedPages([decisionsPage, notes, map], notes: project.memory!, roomID: nil, requestID: nil, now: now)
        let room = { var r = Conversation(); r.projectID = project.id; return r }()
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project]); workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in preconditionFailure("no providers") }, environment: env, workspaceSandbox: env, sqlite: true)
        let pid = store.activeProject!.id
        check(store.activeProject?.decisionsPageID == decisionsPage.id, "setup: the Settled decisions page is the Project's decisions page")
        let grayRecord = store.libraryPages.first { $0.id == grayNote.id }
        check(store.supersedeMemory(grayNote, projectID: pid, pageRevision: grayRecord?.revision, correction: "Welcome card logos are in full color (brand review done).", claim: .jasonDecision) != nil,
              "setup: the grayscale note is corrected through Settings › Memory")
        check(store.setOutdated(store.activeProject!.memory!.first { $0.id == squareNote.id }!, outdated: true, projectID: pid), "setup: the blue-squares note is marked outdated")
        // The Alexandria write context carries pinned pages (North Star, the decisions page) in full.
        let write = store.alexandriaWriteContext
        check(write.contains("PINNED PAGE") && write.contains("Logo row sits under the headline") && !write.contains("grayscale until the brand review") && !write.contains("blue squares"),
              "through the store: a pinned page in full carries neither heading")
        let queries = ["welcome card logo row", "company logo row height", "How tall is the logo row on the welcome card?", "Where do company logos load from?",
                       "ambulance map unit markers", "Do the ambulance map markers pulse?", "What shows inside each map marker?", "Draw the ambulance map units."]
        var logoSeen = 0, mapSeen = 0, logoBack = 0, mapBack = 0
        for query in queries {
            let text = store.memorySelection(query: query).text
            if text.contains("Logo row sits under the headline") || text.contains("Company logo row height") { logoSeen += 1 }
            if text.contains("Unit numbers show inside each map marker") || text.contains("Markers pulse") { mapSeen += 1 }
            if text.contains("grayscale until the brand review") {
                logoBack += 1; print("   came back (grayscale) for: " + query)
                for line in text.components(separatedBy: "\n") where line.contains("grayscale until the brand review") || line.hasPrefix("Matches this request") || line.hasPrefix("User corrections") || line.hasPrefix("DECISIONS PAGE") { print("     | " + line.prefix(220)) }
            }
            if text.contains("blue squares") { mapBack += 1; print("   came back (blue squares) for: " + query) }
        }
        print("INFO entries under the headings reached the briefing: logos \(logoSeen)/\(queries.count), map \(mapSeen)/\(queries.count)")
        check(logoSeen > 0 && mapSeen > 0, "the entries under both headings did reach briefings (the heading path was exercised)")
        check(logoBack == 0, "through the store: the corrected note never returns through a heading, in any of \(queries.count) briefings (\(logoBack) did)")
        check(mapBack == 0, "through the store: the outdated note never returns through a heading, in any of \(queries.count) briefings (\(mapBack) did)")
        store.shutdown()

        print("DecisionsHeadingTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
