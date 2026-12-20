import Foundation

// memory-part2: the pure parts of "one decision, one current answer" (DecisionConflicts,
// MemoryCapsule labels, DecisionsPage page forgetting, AlexandriaReader's pending status).
// The end-to-end checks through real rooms are in MemoryPartTwoTests.

@main struct DecisionConflictTests {
    static func main() throws {
        var passed = 0, failed = 0
        func check(_ ok: Bool, _ label: String) { if ok { passed += 1 } else { failed += 1; print("FAIL " + label) } }
        let now = Date()

        // MARK: Conflicts: (newer, older)
        let conflicts: [(String, String)] = [
            ("Welcome card animation is back on.", "Scrap the welcome card animation."),
            ("Bring back the welcome card animation.", "Scrap the welcome card animation."),
            ("The welcome card animation is restored.", "Drop the welcome card animation."),
            ("Scrap the welcome card animation.", "Welcome card animation is back on."),
            ("Don't ship the welcome card animation.", "Ship the welcome card animation in Beta 17."),
            ("No dark mode toggle in Settings.", "Settings gets a dark mode toggle."),
            ("Turn the completion chime off.", "Turn the completion chime on."),
            ("The completion chime is never played.", "Play the completion chime."),
            ("Logos fade in 200 ms apart on the welcome card.", "Logos fade in 150 ms apart on the welcome card."),
            ("Sidebar width is 280 pt.", "Sidebar width is 240 pt."),
            ("The accent color is #FF8800 for links.", "The accent color is #1F6FEB for links."),
            ("Memory capsule limit is 4000 characters.", "Memory capsule limit is 3000 characters."),
            ("Use Grok for the usage meter instead of Codex.", "Use Codex for the usage meter."),
            ("The installer lane switched to Claude from now on.", "The installer lane belongs to Codex."),
            ("Beta builds are no longer only on the loading dock.", "Beta builds reach testers only through the loading dock."),
            ("Remove the hover effect on welcome card logos.", "Welcome card logos get a hover effect."),
            ("Re-enable the welcome card carousel.", "Disable the welcome card carousel."),
            ("Kill the onboarding tour.", "Keep the onboarding tour."),
            ("Without the onboarding tour from Beta 17.", "Onboarding tour ships in Beta 17."),
            ("The welcome card animation stays cancelled.", "The welcome card animation stays."),
        ]
        for (newer, older) in conflicts { check(DecisionConflicts.contradicts(newer, older), "conflict: “\(newer)” vs “\(older)”") }

        // MARK: Compatible: same subject, no contradiction (or different subjects)
        let compatible: [(String, String)] = [
            ("Welcome card animation honours Reduce Motion: everything appears at once.", "Welcome card animation: company logos fade in 150 ms apart."),
            ("The welcome card animation starts after the headline settles.", "The welcome card animation plays once per launch."),
            ("Welcome card logos sit on a 44 pt baseline grid.", "Welcome card logos stay in full color."),
            ("Welcome card animation is back on.", "Welcome card headline stays sentence case, no exclamation marks."),
            ("Welcome card animation is back on.", "The Staging dock icon stays teal."),
            ("Welcome card animation is back on.", "Codex owns the installer lane."),
            ("No nested tabs in Settings.", "Settings uses card pages like Teammates."),
            ("Logos fade in 150 ms apart.", "The headline settles in 300 ms."),
            ("Scrap the ambulance app map screen.", "Scrap the welcome card animation."),
            ("The welcome card never shows a carousel.", "The welcome card logos stay in full color."),
            ("Status first, details after.", "Plain English with the user."),
            ("Grok keeps its own seat name.", "Renames happen in Settings, never by a teammate."),
            ("Welcome card animation is back on.", "Welcome card animation is back on for Beta 17."),
            ("Don't use API keys before the user has seen a teammate answer.", "First-run setup has five steps."),
            ("The completion chime can be turned off in Settings.", "One completion chime when every teammate has finished."),
            ("Beta 17 ships on Friday.", "Beta 16 shipped on Tuesday."),
            ("Codex reviews every builder handoff.", "Claude builds the welcome card."),
            ("Dark appearance uses partner light-on-dark marks.", "Partner marks keep their own colors."),
            ("Room search results come with message links.", "Memory replacements are proposals the user confirms."),
            ("Ari stays grey in Midnight.", "Midnight is the default dark theme."),
        ]
        for (newer, older) in compatible { check(!DecisionConflicts.contradicts(newer, older), "compatible: “\(newer)” vs “\(older)”") }
        check(DecisionConflicts.repeats("The welcome card animation is back on again.", "Welcome card animation is back on."), "near-repeat in other words")
        check(!DecisionConflicts.repeats("Scrap the welcome card animation.", "Welcome card animation is back on."), "an opposite is not a repeat")

        // MARK: Asking, once per conflict
        let room = UUID()
        func project(_ notes: [MemoryNote]) -> Project { var p = Project(); p.memory = notes; return p }
        let scrap = MemoryNote(kind: "decision", text: "Scrap the welcome card animation.", author: ReplyScroll.userAuthor, createdAt: now.addingTimeInterval(-600), claim: .jasonDecision)
        let unrelated = MemoryNote(kind: "decision", text: "The Staging dock icon stays teal.", author: "Claude", createdAt: now.addingTimeInterval(-900))
        let back = MemoryNote(kind: "decision", text: "Welcome card animation is back on.", author: "Claude", createdAt: now)
        var asked = DecisionConflicts.asking(project([scrap, unrelated, back]), saved: [back.id], room: room)
        check(asked.questions.count == 1, "one question for one conflict")
        let question = asked.questions.first?.question
        check(question?.older == scrap.id && question?.newer == [back.id] && question?.olderHeld == false, "question links older and newer")
        let memory = asked.project.memory ?? []
        check(memory.first { $0.id == back.id }?.pending?.newer == true, "the newer note is pending")
        check(memory.first { $0.id == scrap.id }?.pending == nil && memory.first { $0.id == unrelated.id }?.pending == nil, "the older and unrelated notes stay current")
        // A repeat (exact text saved again is skipped by merge; other words join the open question).
        let again = MemoryNote(kind: "decision", text: "The welcome card animation is back on again.", author: "Codex", createdAt: now.addingTimeInterval(5))
        var p2 = asked.project; p2.memory! += [again]
        let second = DecisionConflicts.asking(p2, saved: [again.id], room: room)
        check(second.questions.isEmpty && second.project.memoryQuestions?.count == 1, "a near-repeat asks nothing new")
        check(second.project.memoryQuestions?.first?.newer == [back.id, again.id] && second.project.memory?.first { $0.id == again.id }?.pending?.newer == true, "a near-repeat waits on the same answer")
        // Answered no: both stay; a later repeat stays current and asks nothing.
        let no = DecisionConflicts.answered(second.project, question: question!.id, replaces: false)!
        check((no.memory ?? []).allSatisfy { $0.pending == nil }, "after no, nothing is pending")
        let later = MemoryNote(kind: "decision", text: "Welcome card animation back on, as agreed.", author: "Grok", createdAt: now.addingTimeInterval(9))
        var p3 = no; p3.memory! += [later]
        let third = DecisionConflicts.asking(p3, saved: [later.id], room: room)
        check(third.questions.isEmpty && third.project.memory?.first { $0.id == later.id }?.pending == nil, "after no, a repeat is current and asks nothing")
        check(DecisionConflicts.answered(no, question: question!.id, replaces: true) == nil, "an answered question can't be answered again")
        // The user's own newer words: the teammate's older note waits.
        let teamOlder = MemoryNote(kind: "decision", text: "Ship the onboarding tour in Beta 17.", author: "Codex", createdAt: now.addingTimeInterval(-300))
        let mine = MemoryNote(kind: "decision", text: "Don't ship the onboarding tour in Beta 17.", author: ReplyScroll.userAuthor, createdAt: now, claim: .jasonDecision)
        let held = DecisionConflicts.asking(project([teamOlder, mine]), saved: [mine.id], room: room)
        check(held.questions.first?.question.olderHeld == true && held.project.memory?.first { $0.id == teamOlder.id }?.pending?.newer == false
              && held.project.memory?.first { $0.id == mine.id }?.pending == nil, "the user's newer words are current; the teammate's older note is on hold")
        // A saver-named replacement, without contradicting words, still asks.
        var named = MemoryNote(kind: "decision", text: "Welcome card uses the new illustration set.", author: "Claude", createdAt: now)
        named.replacesNamed = unrelated.id
        check(DecisionConflicts.asking(project([unrelated, named]), saved: [named.id], room: room).questions.count == 1, "a named replacement asks")
        // Private notes are compared only within their own room.
        var privateBack = back; privateBack.privateRoom = UUID()
        check(DecisionConflicts.asking(project([scrap, privateBack]), saved: [privateBack.id], room: room).questions.isEmpty, "a one-on-one note never conflicts with a shared one")
        // Settling: forgetting a side closes the question and clears pending.
        var forgot = asked.project; forgot.memory!.removeAll { $0.id == scrap.id }
        let settled = DecisionConflicts.settled(forgot)
        check(settled.closed.count == 1 && settled.project.memoryQuestions?.first?.isOpen == false && (settled.project.memory ?? []).allSatisfy { $0.pending == nil }, "Forget closes the question")
        // fix-1: two teammates' versions of one pending decision; forgetting one leaves the question open, naming the other.
        var oneGone = second.project; oneGone.memory!.removeAll { $0.id == back.id }
        let stillOpen = DecisionConflicts.settled(oneGone)
        let standing = stillOpen.project.memoryQuestions?.first
        check(stillOpen.closed.isEmpty && standing?.isOpen == true && standing?.newer == [again.id], "fix-1: forgetting one of two versions leaves the question open, on the other")
        check(stillOpen.renamed.count == 1 && stillOpen.renamed.first?.newer.id == again.id && stillOpen.renamed.first?.older.id == scrap.id, "fix-1: the question is shown again naming the version left")
        check(stillOpen.project.memory?.first { $0.id == again.id }?.pending?.newer == true && stillOpen.project.memory?.first { $0.id == scrap.id }?.pending == nil, "fix-1: the remaining version still waits; the existing decision stays current")
        let renamedText = DecisionConflicts.text(stillOpen.renamed[0].question, newer: stillOpen.renamed[0].newer, saver: stillOpen.renamed[0].newer.author)
        check(renamedText.contains(again.text) && !renamedText.contains(back.text) && !renamedText.contains("closed"), "fix-1: its words name the remaining version, never the forgotten one")
        check(DecisionConflicts.settled(stillOpen.project).renamed.isEmpty && DecisionConflicts.settled(stillOpen.project).closed.isEmpty, "fix-1: settling again changes nothing")
        var bothGone = stillOpen.project; bothGone.memory!.removeAll { $0.id == again.id }
        let nowClosed = DecisionConflicts.settled(bothGone)
        check(nowClosed.closed.count == 1 && nowClosed.project.memoryQuestions?.first?.isOpen == false && (nowClosed.project.memory ?? []).allSatisfy { $0.pending == nil }, "fix-1: forgetting the last version closes it")
        var outdated = asked.project; outdated.memory = outdated.memory!.map { var n = $0; if n.id == back.id { n.outdatedAt = now }; return n }
        check(DecisionConflicts.settled(outdated).project.memoryQuestions?.first?.isOpen == false, "an outdated side closes the question")
        // The message.
        if let first = asked.questions.first {
            let message = DecisionConflicts.message(first)
            check(DecisionConflicts.isQuestion(message) && message.id == first.question.id && message.ask?.question == "Does this replace “Scrap the welcome card animation.”?", "the question reads “Does this replace …?”")
            check(message.ask?.choices == [DecisionConflicts.yes, DecisionConflicts.no], "two choices")
        } else { check(false, "a question message") }

        // MARK: Briefing labels and Forget's exact forms
        let pendingBack = memory.first { $0.id == back.id }!
        let entry = MemoryCapsule.noteEntry(pendingBack)
        check(entry.contains("[" + DecisionConflicts.newerLabel + "]") && entry.contains(back.text), "a pending note is labeled in its entry")
        check(!MemoryCapsule.noteEntry(scrap).contains("Pending"), "a current note has no label")
        let forms = MemoryCapsule.entries(for: back, page: nil)
        check(forms.contains(entry) && forms.contains(MemoryCapsule.noteEntry(back)), "Forget knows the labeled and unlabeled forms")
        let ranked = DecisionsPage.outranked([.init(index: 0, text: "b", title: "b", note: back.id), .init(index: 1, text: "s", title: "s", note: scrap.id)], notes: memory)
        check(ranked.map(\.note) == [scrap.id, back.id], "a pending note goes after every current one")
        let teamNote = MemoryNote(kind: "decision", text: "Welcome card logos fade in 150 ms apart.", author: "Codex", createdAt: now)
        let userNote = MemoryNote(kind: "decision", text: "Welcome card logos fade in together.", author: ReplyScroll.userAuthor, createdAt: now.addingTimeInterval(-50), claim: .jasonDecision)
        let order = DecisionsPage.outranked([.init(index: 0, text: "t", title: "t", note: teamNote.id), .init(index: 1, text: "u", title: "u", note: userNote.id)], notes: [teamNote, userNote])
        check(order.map(\.note) == [userNote.id, teamNote.id], "the user's own words outrank a teammate's note on the same subject")

        // MARK: Forget takes the fact off the decisions page
        func savedNote(_ text: String, author: String = "Codex") -> MemoryNote { MemoryNote(kind: "decision", text: text, author: author, createdAt: now) }
        var pages: [LibraryPage] = []
        let body = "# Settled decisions\n\n## December\n- Dec 11: Settings uses card pages.\n- Dec 15: The demo signs in with the Zephyrine-4471 test account,\n  never a real account.\n- Dec 16: First-run setup never asks for a key.\n\n## The demo signs in with the Zephyrine-4471 test account\nKeep it handy."
        guard case .saved(let saved) = Alexandria.save(&pages, id: UUID(), section: LibrarySection.shared.rawValue, title: "Settled decisions", body: body, author: "Jason", baseRevision: nil, now: now) else { print("FAIL page"); exit(1) }
        let pageID = saved.id
        let cut = DecisionsPage.forgetting(pages, pageID: pageID, forgotten: [savedNote("The demo signs in with the Zephyrine-4471 test account, never a real account."), savedNote("The demo signs in with the Zephyrine-4471 test account.")], remaining: [], author: ReplyScroll.userAuthor)
        let after = cut.pages.first { $0.id == pageID }!.body
        check(!after.contains("Zephyrine"), "the page loses every line with the fact")
        check(after.contains("- Dec 11: Settings uses card pages.") && after.contains("- Dec 16: First-run setup never asks for a key.") && after.contains("Keep it handy."), "the rest of the page stays")
        check(cut.entries == ["- Dec 15: The demo signs in with the Zephyrine-4471 test account,\n  never a real account."], "the removed entry is reported whole")
        check(cut.lines.contains("## The demo signs in with the Zephyrine-4471 test account"), "a heading that is the note is reported")
        check(cut.pages.first { $0.id == pageID }!.revision == 2, "saved as a new revision")
        let untouched = DecisionsPage.forgetting(pages, pageID: pageID, forgotten: [savedNote("Ambulance map uses tiles.")], remaining: [], author: ReplyScroll.userAuthor)
        check(untouched.entries.isEmpty && untouched.pages == pages, "an unrelated Forget leaves the page alone")
        // Sharing the note's topic is not carrying it (scenario H: "Ambulance map pins are hexagons").
        var mapPages: [LibraryPage] = []
        let mapBody = "# Settled decisions\n\n## Ambulance map units are blue squares\n- Unit numbers show inside each ambulance map marker.\n\n## Ambulance map pins are hexagons\n- Ambulance map pins carry the unit's call sign.\n"
        guard case .saved(let mapPage) = Alexandria.save(&mapPages, id: UUID(), section: LibrarySection.shared.rawValue, title: "Settled decisions", body: mapBody, author: "Jason", baseRevision: nil, now: now) else { print("FAIL map page"); exit(1) }
        let mapCut = DecisionsPage.forgetting(mapPages, pageID: mapPage.id, forgotten: [savedNote("Ambulance map pins are hexagons.")], remaining: [], author: ReplyScroll.userAuthor)
        let mapAfter = mapCut.pages.first { $0.id == mapPage.id }!.body
        check(!mapAfter.contains("hexagons") && mapAfter.contains("- Unit numbers show inside each ambulance map marker.") && mapAfter.contains("- Ambulance map pins carry the unit's call sign.")
              && mapAfter.contains("## Ambulance map units are blue squares"), "only the text carrying the forgotten note goes; entries sharing its topic stay")
        // fix-2 (Codex): an ID decides; without one the complete entry must be the note's recorded text.
        let backup = "Enable automatic project backups."
        let a = savedNote(backup), b = savedNote(backup, author: "Claude"), other = savedNote("Staging dock icon stays teal.")
        func signed(_ note: MemoryNote) -> String { "- \(note.text) (\(note.author), Dec 12; note \(note.id.uuidString))" }
        let cases: [(String, Bool)] = [("Enable automatic project backups.", true), ("- Enable automatic project backups", true), ("1. Enable automatic project backups.", true), ("- Enable automatic\n  project backups.", true),
                                 ("- Dec 16: Enable automatic project backups.", true), ("- Dec 16, 2026: Enable automatic project backups.", true), ("- 2026-12-16: Enable automatic project backups.", true),
                                 ("- Enable automatic project backups. — Codex", true), ("- Enable automatic project backups — Codex, Dec 12", true), ("- Enable automatic project backups. (Codex, Dec 12)", true),
                                 ("- Dec 16: Enable automatic project backups. — Codex", true), ("- Enable automatic project backups. — the user", false),
                                 // Any other extra words, before or after, whatever they mean.
                                 ("- Rejected: Enable automatic project backups.", false), ("- Never enable automatic project backups.", false), ("- Do not enable automatic project backups.", false),
                                 ("- Mothballed until spring: Enable automatic project backups.", false), ("- Dec 16: Rejected: Enable automatic project backups.", false), ("- Rejected — Enable automatic project backups.", false),
                                 ("- Rejected. Enable automatic project backups.", false), ("- **Decision:** Enable automatic project backups.", false), ("- December plan: Enable automatic project backups.", false),
                                 ("- Enable automatic project backups: no, never.", false), ("- Enable automatic project backups — rejected.", false), ("- Enable automatic project backups — mothballed", false),
                                 ("- Enable automatic project backups; keep 30 days.", false), ("- Enable automatic project backups. Mothballed.", false), ("- Enable automatic project backups.\n  Mothballed on Dec 17.", false),
                                 ("- Enable automatic project backups (Codex)", false), ("- Enable automatic project backups (mothballed, Dec 12)", false), ("- ~~Enable automatic project backups.~~", false),
                                 ("- Enable automatic project backups?", false), ("- Enable automatic project backups nightly.", false), ("Automatic project backups", false), ("", false)]
        for (text, expected) in cases {
            check(DecisionsPage.carries(text, forgotten: [a], remaining: [other]) == expected, "fix-2: “\(text.replacingOccurrences(of: "\n", with: "⏎"))” \(expected ? "is the note's own entry" : "is a different entry")")
        }
        check(DecisionsPage.carries(signed(a), forgotten: [a], remaining: [b]), "fix-2: the forgotten note's ID decides, even when another note has the same text")
        check(DecisionsPage.carries("- Backups: see [the note](\(Alexandria.pageLink(id: a.id))).", forgotten: [a], remaining: []), "fix-2: its ID in a page link counts")
        check(!DecisionsPage.carries(signed(b), forgotten: [a], remaining: [b]) && !DecisionsPage.carries(signed(b), forgotten: [a], remaining: []), "fix-2: an entry with a different ID stays, even with identical text")
        check(!DecisionsPage.carries("- Enable automatic project backups. (note \(b.id.uuidString), was note \(a.id.uuidString))", forgotten: [a], remaining: [b]), "fix-2: an entry naming both notes is unclear, so it stays")
        check(!DecisionsPage.carries("- Dec 16: " + backup, forgotten: [a], remaining: [b]) && DecisionsPage.carries("- Dec 16: " + backup, forgotten: [a, b], remaining: []), "fix-2: an entry without an ID stays while another note has the same text")
        check(!DecisionsPage.carries("- " + backup, forgotten: [a], remaining: [savedNote("enable automatic project backups")]), "fix-2: the same text in another case counts as the same note")
        // fix-3 (Codex): without an ID, a signed entry is the note's only when the note's own author signed it.
        func takes(_ text: String, _ note: MemoryNote) -> Bool { DecisionsPage.carries(text, forgotten: [note], remaining: []) }
        let claudes = b, users = savedNote(backup, author: ReplyScroll.userAuthor), gone = savedNote(backup, author: "Marigold")
        let byClaude = ["- Enable automatic project backups. — Claude", "- Enable automatic project backups — Claude, Dec 12", "- Enable automatic project backups. (Claude, Dec 12)",
                        "- Dec 16: Enable automatic project backups. — Claude", "- Dec 16: Enable automatic project backups. (Claude, Dec 12)", "- Enable automatic project backups.\n  — Claude"]
        for text in byClaude {
            let shown = text.replacingOccurrences(of: "\n", with: "⏎"), codexs = text.replacingOccurrences(of: "Claude", with: "Codex")
            check(!takes(text, a), "fix-3: “\(shown)” stays when Codex's note is forgotten")
            check(takes(text, claudes), "fix-3: “\(shown)” goes when Claude's note is forgotten")
            check(takes(codexs, a) && !takes(codexs, claudes), "fix-3: the same entry signed by Codex goes with Codex's note only")
        }
        check(takes("- Enable automatic project backups. — the user", users) && !takes("- Enable automatic project backups. — Codex", users), "fix-3: the user's note takes the entry signed for the user, not a teammate's")
        check(takes("- Enable automatic project backups. (Claude, Dec 12; note \(a.id.uuidString))", a) && takes("- Something else. — Claude (note \(a.id.uuidString))", a), "fix-3: the forgotten note's ID decides, whatever the byline says")
        check(!takes("- Enable automatic project backups. — Marigold", a) && !takes("- Enable automatic project backups. — codex", a) && !takes("- Enable automatic project backups. — Codex and Claude", a), "fix-3: a byline Silkwire doesn't recognize keeps the entry")
        check(takes("- Enable automatic project backups. — Marigold", gone) && !takes("- Enable automatic project backups. — Claude", gone), "fix-3: a teammate no longer here still signs by the name on its note")
        check(!DecisionsPage.carries("- Enable automatic project backups. — Codex", forgotten: [a], remaining: [b]), "fix-3: while another note has the same text, an entry without an ID still stays")
        check(!takes("- Teal icons. — Claude", savedNote("Teal icons. — Claude")) && takes("- Teal icons. — Claude", savedNote("Teal icons. — Claude", author: "Claude")), "fix-3: an entry that ends in another author's byline stays, even if the note's own words do too")
        SeatNames.activate(["claude": SeatNamePreference(name: "Steve", authorAliases: ["Claude"])])
        check(takes("- Enable automatic project backups. — Steve", claudes) && takes("- Enable automatic project backups. — Claude", claudes) && !takes("- Enable automatic project backups. — Steve", a), "fix-3: a renamed teammate is the same author under either name")
        SeatNames.activate(["claude": SeatNamePreference(name: "Steve", authorAliases: ["Claude"]), "codex": SeatNamePreference(name: "Codex", authorAliases: ["Steve"])])
        check(!takes("- Enable automatic project backups. — Steve", claudes) && !takes("- Enable automatic project backups. — Steve", a), "fix-3: a name two teammates have had is unclear, so the entry stays")
        SeatNames.activate(nil)
        var signedPages: [LibraryPage] = []
        let signedBody = "# Settled decisions\n\n- Enable automatic project backups. — Claude\n- Enable automatic project backups. — Codex\n- Enable automatic project backups.\n- Enable automatic project backups.\n  — Claude"
        guard case .saved(let signedPage) = Alexandria.save(&signedPages, id: UUID(), section: LibrarySection.shared.rawValue, title: "Settled decisions", body: signedBody, author: "Jason", baseRevision: nil, now: now) else { print("FAIL signed page"); exit(1) }
        let signedCut = DecisionsPage.forgetting(signedPages, pageID: signedPage.id, forgotten: [a], remaining: [other], author: ReplyScroll.userAuthor)
        let signedKept = "# Settled decisions\n\n- Enable automatic project backups. — Claude\n- Enable automatic project backups.\n  — Claude"
        check(signedCut.pages.first { $0.id == signedPage.id }!.body == signedKept, "fix-3: the page keeps exactly Claude's entries")
        check(DecisionsPage.removing(entries: signedCut.entries, lines: Set(signedCut.lines), keeping: signedCut.kept, from: signedBody) == signedKept, "fix-3: a running turn keeps exactly the same entries")
        let labelled = savedNote("Dec 12: Use the teal icon.")
        check(DecisionsPage.carries("- Dec 12: Use the teal icon.", forgotten: [labelled], remaining: []) && !DecisionsPage.carries("- Use the teal icon.", forgotten: [labelled], remaining: []), "fix-2: a note whose own text has a date label is compared with it")
        check(!DecisionsPage.carries("- anything", forgotten: [savedNote(" ")], remaining: []), "fix-2: an empty note matches nothing")
        var backupPages: [LibraryPage] = []
        let keptLines = ["- Never enable automatic project backups.", "- Rejected: Enable automatic project backups.", "- Enable automatic project backups.\n  Mothballed on Dec 17.", "## Automatic project backups", "## Rejected: Enable automatic project backups"]
        let goneLines = ["- Enable automatic project backups.", "- Dec 16: Enable automatic project backups. — Codex", signed(a)]
        let sections: String = "\nOne line.\n\n" + keptLines[3] + "\nAnother line.\n\n" + keptLines[4] + "\nA third line."
        let ordered: [String] = [keptLines[0], goneLines[0], keptLines[1], keptLines[2], goneLines[1], goneLines[2]]
        let opening = "# Settled decisions\n\n", keptItems: String = keptLines[0...2].joined(separator: "\n")
        let backupBody: String = opening + ordered.joined(separator: "\n") + "\n\n## Enable automatic project backups" + sections
        guard case .saved(let backupPage) = Alexandria.save(&backupPages, id: UUID(), section: LibrarySection.shared.rawValue, title: "Settled decisions", body: backupBody, author: "Jason", baseRevision: nil, now: now) else { print("FAIL backup page"); exit(1) }
        let backupCut = DecisionsPage.forgetting(backupPages, pageID: backupPage.id, forgotten: [a], remaining: [other], author: ReplyScroll.userAuthor)
        let backupAfter = backupCut.pages.first { $0.id == backupPage.id }!.body
        check(backupAfter == opening + keptItems + "\n\n## " + DecisionsPage.forgottenHeading + sections,
              "fix-2: the page loses exactly the note's own entries and heading; every other line is unchanged")
        check(backupCut.entries == goneLines, "fix-2: exactly the note's own entries are reported")
        check(backupCut.kept == [keptLines[2]], "fix-2: the kept entry that opens like a removed one is reported, so a running turn keeps it whole")
        // A running turn: the removed entries go, the kept entry's first line stays with the rest of it.
        let running = "HEADER\n" + backupBody + "\nFOOTER"
        let scrubbed = DecisionsPage.removing(entries: backupCut.entries, lines: Set(backupCut.lines), keeping: backupCut.kept, from: running)
        check(scrubbed == "HEADER\n" + opening + keptItems + "\n" + sections + "\nFOOTER", "fix-2: a running turn loses exactly the same text")
        let twinCut = DecisionsPage.forgetting(backupPages, pageID: backupPage.id, forgotten: [a], remaining: [b, other], author: ReplyScroll.userAuthor)
        check(twinCut.entries == [signed(a)] && twinCut.pages.first { $0.id == backupPage.id }!.body == backupBody.replacingOccurrences(of: "\n" + signed(a), with: ""),
              "fix-2: with an identical note left, only the entry with the forgotten note's ID goes")
        // The omission record drops a page entry by its text.
        let omission = DecisionsPage.Omission(line: DecisionsPage.leftOutLine(["Dec 15: The demo", "Dec 11: Settings"], onPage: true)!,
                                              items: [.init(note: nil, title: "Dec 15: The demo", entry: cut.entries[0]), .init(note: nil, title: "Dec 11: Settings", entry: "- Dec 11: Settings uses card pages.")], onPage: true)
        let change = DecisionsPage.forgetting(nil, entries: Set(cut.entries), in: [omission])
        check(change.omissions.first?.items.map(\.title) == ["Dec 11: Settings"], "the entry leaves Left out for space")
        check(DecisionsPage.Omission(payload: omission.payload) == omission, "an omission with entries round-trips")

        // MARK: The reader says pending, never current
        var library = try ProjectMemory.updatedPages([], notes: [back], roomID: nil, requestID: nil, now: now)
        library = ProjectMemory.teammateView(library)
        let read = try AlexandriaReader.perform(.init(action: AlexandriaReader.readAction, startLine: 1, lineCount: 50, pageID: back.id.uuidString), pages: library, waiting: [back.id])
        check((read["memoryStatus"] as? String) == AlexandriaReader.pendingStatus, "a pending note's page reads as pending")
        let search = try AlexandriaReader.perform(.init(action: AlexandriaReader.searchAction, query: "welcome card animation"), pages: library, waiting: [back.id])
        check(((search["results"] as? [[String: Any]]) ?? []).allSatisfy { ($0["memoryStatus"] as? String) != "current" }, "search never calls it current")

        // MARK: Working summary
        let summary = LeanBriefing.workingSummary(requests: ["Plan it."], decided: ["A"], open: ["B"])
        let replaced = LeanBriefing.replacingNotes(summary, with: [LeanBriefing.decidedLine([]), LeanBriefing.openLine([])])
        check(!replaced.contains("- Decided: A") && !replaced.contains("B") && replaced.contains("Plan it."), "a running turn's summary lines are rebuilt")

        print("DecisionConflictTests: \(passed + failed) checks, \(failed) failed")
        if failed > 0 { exit(1) }
    }
}
