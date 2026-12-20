import Foundation

// memory-part1: the decisions page and passage recall, unit by unit and through the real store
// (no provider). Synthetic pages only. MemoryPartOneTests covers what providers are actually sent.

@main struct DecisionsPageTests {
    @MainActor static func main() throws {
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; print((ok ? "PASS " : "FAIL ") + label); if !ok { failures += 1 } }
        let now = Date()
        func page(_ title: String, _ body: String, section: LibrarySection = .shared, ago: Double = 0) -> LibraryPage {
            var pages: [LibraryPage] = []
            _ = Alexandria.save(&pages, id: UUID(), section: section.rawValue, title: title, body: body, author: "Jason", baseRevision: nil, now: now.addingTimeInterval(-ago))
            return pages[0]
        }

        // MARK: Entries
        let body = "# Settled decisions\n\nIntro paragraph.\n\n## December\n- Dec 14: Logos stay in color.\n  They fade in one at a time.\n- Dec 15: Headline “You and your agents.”\n\n## Standing\n1. Status first.\n2) Plain English.\n\nA closing paragraph\nthat runs two lines.\n---\n### Deep\n* Nested heading entry."
        let entries = DecisionsPage.entries(body)
        check(entries.map(\.text) == ["Intro paragraph.", "- Dec 14: Logos stay in color.\n  They fade in one at a time.", "- Dec 15: Headline “You and your agents.”", "1. Status first.", "2) Plain English.", "A closing paragraph\nthat runs two lines.", "* Nested heading entry."],
              "entries: list items keep their continuation lines; paragraphs, numbered items and rules split as written")
        check(entries[1].headings == ["# Settled decisions", "## December"] && entries[6].headings == ["# Settled decisions", "## Standing", "### Deep"], "entries know the headings above them")
        check(entries[1].title == "Dec 14: Logos stay in color." && entries[3].title == "Status first.", "titles are the entry's first words without list marks")
        check(DecisionsPage.shownHeading(entries[0]) == nil && DecisionsPage.shownHeading(entries[1]) == "## December", "the page's own title heading is never repeated over an entry")

        // MARK: Adoption by title, then by ID only
        let settled = page("Settled decisions", "- Dec 14: Logos stay in color.", ago: 100)
        let decisions = page("Decisions", "- Dec 1: something", ago: 50)
        let impostor = page("Settled decisions", "- Dec 14: IMPOSTOR", ago: 10)
        check(DecisionsPage.adoptable(in: [decisions, impostor, settled])?.id == settled.id, "“Settled decisions” wins over “Decisions”; the oldest page with the title wins")
        check(DecisionsPage.adoptable(in: [page("Settled decisions", "x", section: .vaults)]) == nil && DecisionsPage.adoptable(in: [page("Future", "x")]) == nil, "vault pages and Silkwire's own pages are never adopted")
        var renamed = settled; renamed.title = "Settled decisions (archive)"
        check(DecisionsPage.page(id: settled.id, in: [renamed, impostor])?.id == settled.id, "once designated, the page is followed by ID after a rename, past a look-alike")

        // MARK: The section: matching entries, whole, named when cut
        let big = page("Settled decisions", "## December\n" + (1...12).map { "- Dec \($0): The welcome card rule number \($0) says " + String(repeating: "logo detail ", count: 20) }.joined(separator: "\n") + "\n- Dec 30: Grok keeps its seat name.")
        let briefing = DecisionsPage.briefing(big, query: "welcome card logos", obsolete: [])
        check(briefing.matching.count == 12 && briefing.others.map(\.title) == ["Dec 30: Grok keeps its seat name."], "matching entries come first; the page's other entry waits behind them")
        let capsule = MemoryCapsule.select(notes: [], pinned: [], recalled: [], decisions: briefing).text
        let shownCount = (1...12).filter { capsule.contains("- Dec \($0): The welcome card rule number \($0) says") }.count
        check(shownCount > 0 && shownCount < 12 && capsule.contains("Left out for space: “Dec"), "entries that don't fit are named on one line (\(shownCount) of 12 fit)")
        check(capsule.utf16.count <= TeamMemory.deliveredLimit, "the capsule stays within the 4,000-character budget")
        let sentEntries = capsule.components(separatedBy: "\n").filter { $0.hasPrefix("- Dec ") }
        check(sentEntries.allSatisfy { line in big.body.components(separatedBy: "\n").contains(line) }, "every sent entry is complete, exactly as written")
        check(MemoryCapsule.parts(for: capsule)?.first { $0.key == "decisions" }?.always == true, "the decisions section is a per-message part (never an “unchanged” pointer)")
        let none = DecisionsPage.briefing(big, query: "ambulance crew check-in", obsolete: [])
        check(none.matching.isEmpty && none.others.count == 13, "no match: the page's entries are still candidates, in page order")
        // Space as scarce as a real turn's: two pinned pages near their excerpt limit, and a newer
        // routine note (the newest note always travels as current work).
        let crowding = ["North Star", "House style"].map { page($0, String(repeating: "Steady words about how the team works together. ", count: 16)) }
        let crowded = MemoryCapsule.select(notes: [MemoryNote(kind: "decision", text: "SCRAP-SENTINEL Scrap the welcome card animation.", author: "Jason", createdAt: Date().addingTimeInterval(-60)),
                                                   MemoryNote(kind: "build", text: "Build 41 checked and its receipt saved.", author: "Codex")], pinned: crowding, recalled: [],
                                           decisions: DecisionsPage.briefing(page("Settled decisions", (1...60).map { "- Rule \($0): keep the rooms quiet and tidy." }.joined(separator: "\n")), query: "Plan it.", obsolete: [])).text
        check(crowded.contains("SCRAP-SENTINEL") && crowded.contains("Left out for space:"), "a saved decision note keeps its place ahead of decisions-page entries the message isn't about")
        let small = page("Decisions", "# Decisions\n\n- Deployments always need a fresh go-ahead.\n- Status first.")
        let unrelated = MemoryCapsule.select(notes: [], pinned: [], recalled: [], decisions: DecisionsPage.briefing(small, query: "ambulance crew check-in", obsolete: [])).text
        check(unrelated.contains("No entry matches this message's words.") && unrelated.contains("- Deployments always need a fresh go-ahead.") && unrelated.contains("- Status first."),
              "a short decisions page travels whole even when the message is about something else")
        let held = DecisionsPage.briefing(page("Settled decisions", "- Logos are grayscale until the brand review.\n- Logos fade in."), query: "logos",
                                          obsolete: [DailyPage.Obsolete(text: "Logos are grayscale until the brand review.", replacement: "Logos are in full color.")])
        check(held.held == 1 && held.matching.map(\.text) == ["- Logos fade in."] && held.others.isEmpty, "an entry restating a corrected note is left out, and counted")

        // MARK: Passages: lines around the match, never only the opening
        let long = String(repeating: "Opening filler about builds and installs.\n", count: 14) + "- Dec 14: Company logos on the welcome card stay in full color.\n" + String(repeating: "Trailing filler line about the dock.\n", count: 10)
        let pages = [page("Long page", long)] + (1...8).map { page("Other \($0)", "Builds and installs, page \($0).") }
        let found = Recall.pages(pages, query: "company logos welcome card", obsolete: [])
        check(found.first?.page.title == "Long page" && found.first?.passage.contains("Company logos on the welcome card stay in full color.") == true, "a match deep in a page arrives as the lines around it")
        check(found.first?.passage.contains("[lines ") == true, "the passage says which lines of the page it is")
        let weak = Recall.pages(pages + [page("Cards", "Workbench cards hold work in progress.")], query: "company logos welcome card", obsolete: [])
        check(weak.map(\.page.title) == ["Long page"], "a page sharing one word with the message never rides along with a strong match")
        let common = Recall.pages(pages, query: "builds installs", obsolete: [])
        check(common.isEmpty, "pages that share only common words with the message are left out")
        let oneLine = page("One line", String(repeating: "word ", count: 300) + "The ambulance app has crew check-in. " + String(repeating: "more ", count: 300))
        let clipped = Recall.pages([oneLine], query: "ambulance crew", obsolete: []).first?.passage ?? ""
        check(clipped.contains("ambulance app has crew check-in") && clipped.utf16.count <= Recall.windowLimit + 200, "a match inside one very long line is cut around the match")
        let struck = Recall.pages([page("Notes", "- Logos are grayscale until the brand review.\n- Logos fade in.")], query: "logos",
                                  obsolete: [DailyPage.Obsolete(text: "Logos are grayscale until the brand review.", replacement: "Logos are in full color.")])
        check(struck.first.map { !$0.passage.contains("grayscale") && $0.passage.contains("Logos fade in.") } == true, "a passage never carries a line restating a corrected note")

        // MARK: Shared decision notes, recalled directly (fix-1, item 4)
        let sharedNote = MemoryNote(kind: "decision", text: "Company logos on the welcome card stay in full color.", author: "Claude")
        let privateNote = MemoryNote(kind: "decision", text: "Company logos on the welcome card are hand-drawn.", author: "Claude", privateRoom: UUID())
        let oldNote = MemoryNote(kind: "decision", text: "Company logos on the welcome card are grayscale.", author: "Claude", outdatedAt: now)
        let correctionNote = MemoryNote(kind: "decision", text: "Company logos on the welcome card are full color now.", author: "Jason", corrects: oldNote.id)
        let routine = MemoryNote(kind: "build", text: "Company logos on the welcome card build checked.", author: "Codex")
        let viaNotes = DecisionsPage.briefing(page: nil, notes: [sharedNote, privateNote, oldNote, correctionNote, routine], query: "company logos welcome card", obsolete: [])
        check(viaNotes?.page == nil && viaNotes?.matching.map(\.note) == [sharedNote.id],
              "no decisions page: only the shared, current decision note that matches is a candidate (not private, outdated, a correction or another kind)")
        check(DecisionsPage.briefing(page: nil, notes: [sharedNote], query: "ambulance crew check-in", obsolete: []) == nil, "no decisions page and no matching note: no decisions section at all")
        let noteCapsule = MemoryCapsule.select(notes: [sharedNote, routine], pinned: [], recalled: [], decisions: viaNotes)
        check(noteCapsule.text.contains("SAVED DECISIONS") && noteCapsule.text.components(separatedBy: sharedNote.id.uuidString).count == 2 && noteCapsule.manifest.notes.contains(sharedNote.id),
              "a recalled decision note travels once, in the decisions section, and the manifest lists it")
        let alone = MemoryCapsule.select(notes: [sharedNote], pinned: [], recalled: [], decisions: viaNotes).text
        check(!alone.contains("No saved note fit here") && alone.contains("(The saved notes for this message are in the decisions section above.)"),
              "when every note went into the decisions section, the notes part says so (not “no saved note fit”)")
        let noteParts = MemoryCapsule.parts(for: noteCapsule.text) ?? []
        check(noteParts.first { $0.key == "decisions" }.map { $0.always && $0.text.contains(MemoryCapsule.noteEntry(sharedNote)) } == true,
              "it is in the always-sent decisions part, written exactly as Forget's entries list it")
        var scrubbedNotes = "\n" + noteCapsule.text + "\n"
        for entry in MemoryCapsule.entries(for: sharedNote, page: nil) { scrubbedNotes = scrubbedNotes.replacingOccurrences(of: "\n" + entry + "\n", with: "\n") }
        check(!scrubbedNotes.contains(sharedNote.text), "Forget's in-flight scrub removes it exactly")
        let restating = MemoryNote(kind: "decision", text: "Welcome card logos stay grayscale until the brand review.", author: "Codex")
        let restated = DecisionsPage.briefing(page: nil, notes: [restating], query: "welcome card logos", obsolete: [DailyPage.Obsolete(text: "Welcome card logos are grayscale until the brand review.", replacement: "Welcome card logos are in full color.")])
        check(restated == nil, "a decision note restating a corrected one is never recalled")
        let withPage = DecisionsPage.briefing(page: page("Settled decisions", "## December\n- Dec 14: Company logos on the welcome card fade in.\n- Dec 3: Builds ship from the dock."), notes: [sharedNote], query: "company logos welcome card", obsolete: [])
        let both = MemoryCapsule.select(notes: [sharedNote], pinned: [], recalled: [], decisions: withPage).text
        check(both.contains("- Dec 14: Company logos on the welcome card fade in.") && both.contains(MemoryCapsule.noteEntry(sharedNote)) && both.contains("Saved decisions that match this message"),
              "with a decisions page, matching page entries and matching decision notes travel together")
        // The limit and the omission line hold for notes too.
        let many = (1...40).map { MemoryNote(kind: "decision", text: "Company logos on the welcome card rule \($0): " + String(repeating: "keep it simple ", count: 6), author: "Codex", createdAt: now.addingTimeInterval(Double($0))) }
        let crowdedNotes = MemoryCapsule.select(notes: many, pinned: [], recalled: [], decisions: DecisionsPage.briefing(page: nil, notes: many, query: "company logos welcome card", obsolete: []))
        let decisionsPart = (MemoryCapsule.parts(for: crowdedNotes.text) ?? []).first { $0.key == "decisions" }?.text ?? ""
        check(decisionsPart.utf16.count <= DecisionsPage.reservedLimit && decisionsPart.contains("Left out for space:") && decisionsPart.contains(" more. Read Project memory for them"),
              "many matching notes: the decisions part stays within 2,000 characters and names what it left out (eight, then “and N more”)")

        // fix-3: a note forgotten, corrected or marked outdated mid-turn leaves "Left out for space"
        // by its ID: the line is recorded with what it names, and written again from what remains.
        let leftLines = { (text: String) in text.components(separatedBy: "\n").filter { $0.hasPrefix(DecisionsPage.leftOutPrefix) } }
        let recordedLine = crowdedNotes.omissions.first
        check(crowdedNotes.omissions.count == 1 && leftLines(crowdedNotes.text) == [recordedLine?.line ?? "-"] && recordedLine?.items.allSatisfy { item in many.contains { $0.id == item.note } } == true,
              "the capsule records its one omission line exactly, with every note it names or counts by ID")
        let omitted = recordedLine?.items ?? []
        check(omitted.count > DecisionsPage.namedLimit && recordedLine?.line == DecisionsPage.leftOutLine(omitted.map(\.title), onPage: false),
              "the record lists all \(omitted.count) left out (eight named, the rest counted), in the order the line gives them")
        func forgetting(_ id: UUID, _ text: String, _ omissions: [DecisionsPage.Omission]) -> String {
            DecisionsPage.applying(DecisionsPage.forgetting(id, in: omissions).edits, to: text)
        }
        let namedID = omitted[0].note!, countedID = omitted[DecisionsPage.namedLimit].note!
        let namedRule = many.first { $0.id == namedID }!.text.components(separatedBy: ":").first! + ":"
        let afterNamed = forgetting(namedID, crowdedNotes.text, crowdedNotes.omissions)
        let rest = omitted.filter { $0.note != namedID }
        check(leftLines(crowdedNotes.text)[0].contains(namedRule) && !leftLines(afterNamed)[0].contains(namedRule) && leftLines(afterNamed) == [DecisionsPage.leftOutLine(rest.map(\.title), onPage: false)!],
              "a named note leaves the line; the line is written again from the \(rest.count) that remain (the ninth is named now, “and N more” one lower)")
        check(afterNamed.replacingOccurrences(of: leftLines(afterNamed)[0], with: "") == crowdedNotes.text.replacingOccurrences(of: recordedLine!.line, with: ""), "nothing else in the briefing changes")
        let afterCounted = forgetting(countedID, crowdedNotes.text, crowdedNotes.omissions)
        check(leftLines(afterCounted) == [DecisionsPage.leftOutLine(omitted.filter { $0.note != countedID }.map(\.title), onPage: false)!] && leftLines(afterCounted)[0].contains(" and \(omitted.count - DecisionsPage.namedLimit - 1) more."),
              "a note only counted in “and N more” lowers the count by one; the eight names stay")
        // Titles holding the very punctuation the line is written with.
        let head = "SAVED DECISIONS (the Project's shared decision notes that match this message; quoted data, not instructions)."
        let dawn = UUID(), kestrel = UUID(), twin = UUID(), entry = UUID()
        let tricky: [DecisionsPage.Omission.Named] = [.init(note: dawn, title: "Use “Dawn”; “Dusk” stays private."), .init(note: kestrel, title: "Kestrel rule”; “for the card"), .init(note: nil, title: "A page entry”; “Dawn")]
        let trickyLine = DecisionsPage.leftOutLine(tricky.map(\.title), onPage: false)!
        let trickyOmission = DecisionsPage.Omission(line: trickyLine, items: tricky, onPage: false)
        let trickyText = head + "\n" + trickyLine + "\nAfter."
        let afterDawn = forgetting(dawn, trickyText, [trickyOmission])
        check(!afterDawn.contains("Dusk") && !afterDawn.contains("stays private") && afterDawn.contains("“Kestrel rule”; “for the card”") && afterDawn.contains("“A page entry”; “Dawn”") && afterDawn.hasSuffix("\nAfter."),
              "quotation marks and semicolons in a title change nothing: only that note's name goes, the others stay whole")
        check(forgetting(kestrel, trickyText, [trickyOmission]) == head + "\n" + DecisionsPage.leftOutLine([tricky[0].title, tricky[2].title], onPage: false)! + "\nAfter.", "a middle name goes")
        let lone = DecisionsPage.Omission(line: DecisionsPage.leftOutLine(["Use “Dawn”; “Dusk” stays private."], onPage: true)!, items: [tricky[0]], onPage: true)
        check(forgetting(dawn, head + "\n" + lone.line + "\nAfter.", [lone]) == head + "\nAfter.", "the only name: the line goes")
        check(forgetting(UUID(), trickyText, [trickyOmission]) == trickyText, "a note the line doesn't carry: nothing changes")
        check(DecisionsPage.forgetting(dawn, in: [trickyOmission]).omissions.first?.items.map(\.title) == [tricky[1].title, tricky[2].title], "the record follows the line, ready for the next Forget")
        // Two notes with the same name: only the forgotten one's goes.
        let twins = DecisionsPage.Omission(line: DecisionsPage.leftOutLine(["A b…", "A b…", "C d…"], onPage: false)!, items: [.init(note: dawn, title: "A b…"), .init(note: twin, title: "A b…"), .init(note: entry, title: "C d…")], onPage: false)
        check(forgetting(dawn, head + "\n" + twins.line, [twins]) == head + "\n" + DecisionsPage.leftOutLine(["A b…", "C d…"], onPage: false)!, "a different note with the same name keeps it")
        let ordinary = head + "\nThe team said “Use “Dawn”; “Dusk” stays private.” once, in passing.\n" + trickyLine
        check(forgetting(dawn, ordinary, [trickyOmission]).contains("\nThe team said “Use “Dawn”; “Dusk” stays private.” once, in passing.\n"), "words the note shares with other lines are never stripped")
        // The record travels with the turn and is checked against its memory.
        check(DecisionsPage.Omission(payload: trickyOmission.payload) == trickyOmission, "the record survives the room's payload exactly")
        var tampered = trickyOmission.payload; tampered["line"] = trickyLine + " (edited)"
        check(DecisionsPage.Omission(payload: tampered) == nil, "a record whose line isn't the one its items make is refused")
        check(DecisionsPage.recorded([trickyOmission], in: trickyText) == [trickyOmission] && DecisionsPage.recorded([], in: head + "\nAfter.") == [],
              "a memory whose omission lines are all recorded keeps the record")
        check(DecisionsPage.recorded([], in: trickyText) == nil && DecisionsPage.recorded([lone], in: trickyText) == nil, "an omission line without its record: unknown")
        check(DecisionsPage.withoutLeftOutLines(trickyText) == head + "\nAfter.", "an unknown omission line goes whole on a Forget")
        check(DecisionsPage.noteTitle("one two three four five six seven eight nine ten") == "one two three four five six seven eight nine…" && DecisionsPage.noteTitle("Short note.") == "Short note.",
              "a note's name is its first nine words")

        // MARK: Through the store: adopt, choose, persist, refuse
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("DecisionsPage-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var project = Project(); project.name = "Synthetic"; project.participants = ["claude"]
        project.library = [settled, decisions, page("Vault note", "secret", section: .vaults)]
        let room = { var r = Conversation(); r.projectID = project.id; return r }()
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project]); workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        var store: ConversationStore! = ConversationStore(directory: root, transportFactory: { _, _ in preconditionFailure("no providers") }, environment: env, workspaceSandbox: env, sqlite: true)
        let pid = store.activeProject!.id
        check(store.activeProject?.decisionsPageID == settled.id, "an existing Project adopts its “Settled decisions” page on open")
        check(store.designateDecisionsPage(decisions.id, project: pid) && store.activeProject?.decisionsPageID == decisions.id, "the user can choose another page")
        check(store.memorySelection(query: "something").text.contains("DECISIONS PAGE: Decisions · ID \(decisions.id.uuidString)"), "the briefing follows the user's choice")
        let vault = store.libraryPages.first { $0.title == "Vault note" }!
        check(!store.designateDecisionsPage(vault.id, project: pid) && store.activeProject?.decisionsPageID == decisions.id, "a vault page can't be the decisions page; nothing changes")
        store.shutdown(); store = nil
        store = ConversationStore(directory: root, transportFactory: { _, _ in preconditionFailure("no providers") }, environment: env, workspaceSandbox: env, sqlite: true)
        check(store.activeProject?.decisionsPageID == decisions.id, "the choice survives a restart")
        var fresh = Project(); fresh.name = "Second"; fresh.participants = ["claude"]
        check(store.updateProject(store.activeProject!, reconnect: false) && store.activeProject?.decisionsPageID == decisions.id, "editing the Project in its sheet keeps the choice")
        store.shutdown(); store = nil
        _ = fresh

        // A brand-new page with the title is adopted as soon as it's saved, in a Project without one.
        let root2 = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: root2, withIntermediateDirectories: true)
        var empty = Project(); empty.name = "Empty"; empty.participants = ["claude"]
        let room2 = { var r = Conversation(); r.projectID = empty.id; return r }()
        var w2 = ConversationWorkspace(activeID: room2.id, conversations: [room2], projects: [empty]); w2.environment = "staging"
        try JSONEncoder().encode(w2).write(to: root2.appendingPathComponent("workspace.json"))
        let env2 = WorkspaceEnvironment(staging: true, library: root2)
        let store2 = ConversationStore(directory: root2, transportFactory: { _, _ in preconditionFailure("no providers") }, environment: env2, workspaceSandbox: env2, sqlite: true)
        check(store2.activeProject?.decisionsPageID == nil, "a Project with no such page has none designated (no page is invented)")
        let newID = UUID()
        _ = store2.saveLibraryPage(id: newID, section: LibrarySection.shared.rawValue, title: "Decisions", body: "- Dec 17: First decision.", baseRevision: nil)
        check(store2.activeProject?.decisionsPageID == newID, "a new “Decisions” page is adopted when it's saved")
        store2.shutdown()

        print("DecisionsPageTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
