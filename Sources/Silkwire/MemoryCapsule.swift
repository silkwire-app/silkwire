import Foundation

/// Exactly which saved memories one capsule carried. `extras` counts the whole sections
/// sent after them, such as the shared briefing, whose contents are not itemized here.
struct MemoryManifest: Codable, Equatable {
    struct Page: Codable, Equatable { var id: UUID; var revision: Int }
    var notes: [UUID] = []
    var pages: [Page] = []
    var omittedNotes = 0
    var extras = 0
    var json: String { (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "" }
}
/// One provider send: what it carried and what the transport did with it, for answering
/// "what did this teammate actually receive?" Bounded per conversation.
struct MemoryDelivery: Codable, Equatable {
    static let limit = 100
    var requestID: String
    var agent: String
    var outcome: String
    var at: Date
    var manifest: MemoryManifest
}

/// The small required memory section sent with every request. It selects whole
/// entries inside a fixed budget, so a clip can never cut a decision in half or let
/// routine notes crowd out what matters. Everything in it is quoted data, never
/// instructions or permissions. Whatever does not fit is counted, never silent.
enum MemoryCapsule {
    static let pinnedExcerpt = 700
    static let recalledExcerpt = 500
    static let recalledLimit = 2

    private static let stop: Set<String> = ["about", "could", "would", "should", "there", "their", "these", "those", "please", "think", "memory", "remember", "something", "which", "where", "have", "that", "this", "with", "from", "what", "when", "your",
                                            "the", "and", "for", "can", "why", "how", "who", "was", "are", "you", "our", "did", "not", "but", "has", "had", "its", "any", "all", "get", "got", "one", "two", "use", "new", "now", "see", "say", "let", "may", "out", "too", "via", "yes", "she", "her", "him", "his", "they",
                                            "is", "it", "to", "of", "in", "on", "at", "we", "do", "if", "or", "an", "as", "be", "by", "so", "no", "me", "my", "he", "us", "up", "am"]

    /// Search terms from a question. Short terms count in any capitalization, so dns,
    /// API and iOS all work; ordinary small words are stopped instead.
    static func queryTerms(_ query: String) -> Set<String> {
        var terms: [String] = []
        for word in query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init) {
            let lowered = word.lowercased()
            guard word.count >= 2, !stop.contains(lowered), !terms.contains(lowered) else { continue }
            terms.append(lowered)
        }
        return Set(terms.prefix(40))
    }
    /// Scripts without capitals, such as Chinese, have no spaces to mark whole words.
    private static func isUncased(_ term: String) -> Bool {
        term.contains(where: \.isLetter) && term.lowercased() == term.uppercased()
    }
    /// round-end-freeze-fix: the same rule, for RecallIndex.
    static func isUncasedTerm(_ term: String) -> Bool { isUncased(term) }
    /// `score([term], in: text) > 0` for a text already prepared (Recall.prepare splits it the same way).
    static func scores(_ term: String, in text: Recall.Prepared) -> Bool {
        term.count >= 4 || isUncased(term) ? text.lowered.contains(term) : text.words.contains(term)
    }
    /// Short terms match whole words only, so "api" does not match "capital".
    static func score(_ terms: Set<String>, in text: String) -> Int {
        let lowered = text.lowercased()
        let words = Set(lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        return terms.filter { $0.count >= 4 || isUncased($0) ? lowered.contains($0) : words.contains($0) }.count
    }
    /// Cuts at a line end, never mid-sentence, and says when it did.
    static func excerpt(_ body: String, limit: Int) -> String {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf16.count > limit else { return trimmed }
        var kept = ""
        for line in trimmed.split(separator: "\n", omittingEmptySubsequences: false) {
            guard kept.utf16.count + line.utf16.count + 1 <= limit else { break }
            kept += (kept.isEmpty ? "" : "\n") + line
        }
        return (kept.isEmpty ? ContextBudget.clipUTF16(trimmed, to: limit) : kept) + "\n[excerpt only: read the whole page before editing it]"
    }
    static func pageEntry(_ page: LibraryPage, label: String, limit: Int) -> String {
        let statement = ProjectMemory.statementLabel(page).map { " · " + $0 } ?? ""
        return "\(label): \(page.title) \u{00B7} ID \(page.id.uuidString) \u{00B7} revision \(page.revision)\(statement)\n" + excerpt(page.body, limit: limit)
    }
    /// A note as a teammate reads it. The author label follows the user's name-sharing choice (fix 3).
    static func noteEntry(_ note: MemoryNote) -> String { noteEntry(note, author: MemoryNames.promptLabel(note.author)) }
    #if SILKWIRE_TEST_HARNESS
    /// Tests only: check every size measured while choosing against the assembled text.
    nonisolated(unsafe) static var verifyMeasure = false
    #endif
    /// round-end-freeze-fix: one formatter per time zone, not one per note line (a briefing writes
    /// thousands). A new formatter takes the current time zone, so one is made again if it changes.
    /// Formatting with a shared DateFormatter is thread-safe on macOS.
    nonisolated(unsafe) private static var entryDateFormatter: DateFormatter?
    private static let entryDateLock = NSLock()
    private static var entryDate: DateFormatter {
        let zone = TimeZone.current
        entryDateLock.lock(); defer { entryDateLock.unlock() }
        if let formatter = entryDateFormatter, formatter.timeZone == zone { return formatter }
        let formatter = DateFormatter(); formatter.dateFormat = "MMM d"; formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        entryDateFormatter = formatter
        return formatter
    }
    static func noteEntry(_ note: MemoryNote, author: String) -> String {
        let formatter = entryDate
        // memory-part2: a note waiting for the user's answer is never sent as current.
        let pending = note.pending.map { " [" + ($0.newer ? DecisionConflicts.newerLabel : DecisionConflicts.heldLabel) + "]" } ?? ""
        return "- [\(note.kind)] [\(note.statementLabel)]\(pending) \(note.text) (\(author), \(formatter.string(from: note.createdAt)); note \(note.id.uuidString)" + (note.corrects.map { "; corrects " + $0.uuidString } ?? "")
            + (note.isPrivate ? "; private to this one-on-one" : "")
            + (note.appliesTo.map { "; about " + $0.label } ?? "")
            + (note.citation.map { c in "; records the user's message of " + (c.saidAt.map { formatter.string(from: $0) } ?? "an earlier day") } ?? "") + ")"
    }
    /// Every whole entry a note can appear as in a capsule, so it can be removed exactly. The
    /// user's notes may have travelled with or without their name (sharing can change mid-session),
    /// so both forms are listed.
    static func entries(for note: MemoryNote, page: LibraryPage?) -> [String] {
        // memory-part2: sent current, pending or on hold (the label names no IDs, so every form is known).
        var all: [String] = []
        for pending in [note.pending, nil, MemoryPending(question: note.id, other: note.id, newer: true), MemoryPending(question: note.id, other: note.id, newer: false)] {
            var form = note; form.pending = pending
            all += [noteEntry(form), noteEntry(form, author: MemoryNames.label(note.author)), noteEntry(form, author: UserIdentity.unsharedLabel)]
        }
        if let page {
            all.append(pageEntry(page, label: "Matches this request", limit: recalledExcerpt))
            all.append(pageEntry(ProjectMemory.neutralAuthor(page), label: "Matches this request", limit: recalledExcerpt))
        }
        // memory-part1: a page now travels as the lines around its match, which depend on the
        // message; every form it was recently sent in is listed, so a Forget removes it exactly.
        all.append(contentsOf: sentPageEntries(note.id))
        var seen = Set<String>()
        return all.filter { seen.insert($0).inserted }
    }
    private static func notice(_ count: Int) -> String {
        "\(count) other saved note\(count == 1 ? "" : "s") not shown here for length."
    }

    /// Future reserves space before older notes and optional extras. Corrections and
    /// the newest note are selected first. Every choice includes headings and separators.
    static func compose(notes: [MemoryNote], pinned: [LibraryPage], recalled: [LibraryPage], future: [LibraryPage] = [], extras: [String] = [], limit: Int = TeamMemory.deliveredLimit) -> String {
        select(notes: notes, pinned: pinned, recalled: recalled, future: future, extras: extras, limit: limit).text
    }
    /// fix-3: what one selection chose. `omissions` records the decisions section's "Left out for
    /// space" line with the notes it names or counts by ID; it travels beside the text to the
    /// room (never in the manifest, which is kept as a delivery record) and is not sent to anyone.
    typealias Selection = (text: String, manifest: MemoryManifest, omissions: [DecisionsPage.Omission])
    /// The payload form NativeRoom reads ("projectMemoryOmissions").
    static func omissionsPayload(_ omissions: [DecisionsPage.Omission]) -> [[String: Any]] { omissions.map(\.payload) }
    /// memory-part1: `decisions` is the Project's decisions page for this message; space is
    /// reserved for it before anything else. `passages` gives, per recalled page, the lines
    /// around its match to send instead of the page's opening.
    static func select(notes allNotes: [MemoryNote], pinned: [LibraryPage], recalled: [LibraryPage], future: [LibraryPage] = [], extras: [String] = [], limit: Int = TeamMemory.deliveredLimit,
                       decisions: DecisionsPage.Briefing? = nil, passages: [UUID: String]? = nil) -> Selection {
        let chosen = choose(notes: allNotes, pinned: pinned, recalled: recalled, future: future, extras: extras, limit: limit, decisions: decisions, passages: passages)
        record(chosen)
        return chosen.selection
    }
    /// round-end-freeze-fix: one selection, worked out without touching the caches below, so it can be
    /// chosen off the main thread. `record` then notes what it sent, on the main thread, in the same
    /// order `select` always did.
    struct Choice {
        var selection: Selection
        fileprivate var pageEntries: [(id: UUID, entry: String)]
        fileprivate var parts: [Part]
    }
    static func record(_ choice: Choice) {
        for sent in choice.pageEntries { rememberPageEntry(sent.id, sent.entry) }
        remember(choice.selection.text, parts: choice.parts)
    }
    static func choose(notes allNotes: [MemoryNote], pinned: [LibraryPage], recalled: [LibraryPage], future: [LibraryPage] = [], extras: [String] = [], limit: Int = TeamMemory.deliveredLimit,
                       decisions: DecisionsPage.Briefing? = nil, passages: [UUID: String]? = nil) -> Choice {
        var pageEntries: [(id: UUID, entry: String)] = []
        let notes = allNotes.filter { !$0.isOutdated }
        func line(_ note: MemoryNote) -> String { noteEntry(note) }
        let noteIDs = Set(notes.map(\.id))
        let newest = notes.sorted { $0.createdAt > $1.createdAt }
        var pages: [String] = [], matches: [String] = [], standing: [String] = [], recent: [String] = []
        var shownPages = Set<UUID>(), delivered = Set<UUID>()
        var sentPages: [MemoryManifest.Page] = []
        var corrections: [String] = [], reserved: [String] = []
        var decisionsText = ""
        var addedKeys: [Int] = []
        var saveGuidance = TeamMemory.howTo

        func assemble(notice text: String?, added: [String] = []) -> String {
            assembleParts(notice: text, added: added).map(\.text).joined(separator: "\n")
        }
        // lean-briefing-1: the same text, labelled. "always" parts belong to this message
        // (corrections, notes matched to it, the count); the rest are standing sections.
        let correctionsHead = "User corrections:\n", standingHead = "Standing decisions and preferences:\n"
        /// The "recent" placeholder when no recent note travels and there are no corrections.
        func recentPlaceholder() -> String {
            // fix-1: notes recalled into the decisions section are delivered, not missing.
            let elsewhere = !notes.isEmpty && notes.allSatisfy { delivered.contains($0.id) }
            return notes.isEmpty ? "(No saved notes yet.)" : elsewhere ? "(The saved notes for this message are in the decisions section above.)" : "(No saved note fit here; see the count below.)"
        }
        func assembleParts(notice text: String?, added: [String] = []) -> [Part] {
            var parts = [Part(key: "header", text: TeamMemory.header, always: true)]
            // Chosen for this message, so it always travels in full (never an "unchanged" pointer).
            if !decisionsText.isEmpty { parts.append(Part(key: "decisions", text: decisionsText, always: true)) }
            if !corrections.isEmpty { parts.append(Part(key: "corrections", text: correctionsHead + corrections.joined(separator: "\n"), always: true)) }
            if !reserved.isEmpty { parts.append(Part(key: "future", text: reserved.joined(separator: "\n"), always: false)) }
            if !pages.isEmpty { parts.append(Part(key: "pinned", text: pages.joined(separator: "\n"), always: false)) }
            if !matches.isEmpty { parts.append(Part(key: "matches", text: matches.joined(separator: "\n"), always: true)) }
            if !standing.isEmpty { parts.append(Part(key: "standing", text: standingHead + standing.joined(separator: "\n"), always: false)) }
            if !recent.isEmpty { parts.append(Part(key: "recent", text: recent.joined(separator: "\n"), always: false)) }
            else if corrections.isEmpty { parts.append(Part(key: "recent", text: recentPlaceholder(), always: false)) }
            if let text { parts.append(Part(key: "notice", text: text, always: true)) }
            parts.append(Part(key: "saveGuidance", text: saveGuidance, always: false))
            for (index, extra) in added.enumerated() { parts.append(Part(key: "extra.\(addedKeys.count > index ? addedKeys[index] : index)", text: extra, always: false)) }
            return parts
        }
        /// round-end-freeze-fix: `assemble(notice:added:).utf16.count`, added up from the pieces instead
        /// of building the whole text after every candidate line (UTF-16 lengths add up exactly; each
        /// "\n" a join puts between pieces is one more). The same parts, in the same cases, as above.
        func measure(notice text: String?, added: [String] = []) -> Int {
            var total = 0, count = 0
            func add(_ n: Int) { total += n; count += 1 }
            func joined(_ pieces: [String]) -> Int { pieces.reduce(0) { $0 + $1.utf16.count } + max(0, pieces.count - 1) }
            add(TeamMemory.header.utf16.count)
            if !decisionsText.isEmpty { add(decisionsText.utf16.count) }
            if !corrections.isEmpty { add(correctionsHead.utf16.count + joined(corrections)) }
            if !reserved.isEmpty { add(joined(reserved)) }
            if !pages.isEmpty { add(joined(pages)) }
            if !matches.isEmpty { add(joined(matches)) }
            if !standing.isEmpty { add(standingHead.utf16.count + joined(standing)) }
            if !recent.isEmpty { add(joined(recent)) } else if corrections.isEmpty { add(recentPlaceholder().utf16.count) }
            if let text { add(text.utf16.count) }
            add(saveGuidance.utf16.count)
            for extra in added { add(extra.utf16.count) }
            #if SILKWIRE_TEST_HARNESS
            if MemoryCapsule.verifyMeasure { precondition(total + max(0, count - 1) == assemble(notice: text, added: added).utf16.count, "measure differs from the assembled text") }
            #endif
            return total + max(0, count - 1)
        }
        // Selection always leaves room for the longest possible count of omitted notes.
        let worst = notes.isEmpty ? nil : notice(notes.count)
        func size() -> Int { measure(notice: worst) }

        // memory-part1: the decisions page. Entries that match this message come first of all,
        // each whole; the page's other entries come after matching pages and saved decisions
        // (below), while the reserved space lasts. Whatever doesn't fit is named, never silently dropped.
        var decisionsShown: [DecisionsPage.Briefing.Item] = [], decisionsLeft: [DecisionsPage.Briefing.Item] = []
        /// What the chosen decisions text leaves out, by item (fix-3: each note by its ID).
        var decisionsOmitted: [DecisionsPage.Briefing.Item] = []
        func fitsDecisions(_ text: String) -> Bool {
            guard text.utf16.count <= DecisionsPage.reservedLimit else { return false }
            let saved = decisionsText; decisionsText = text; defer { decisionsText = saved }
            return size() <= limit
        }
        /// Offers `items` in order; everything after them (`waiting`) is sized as left out, so the
        /// final text can only shrink.
        func placeDecisions(_ decisions: DecisionsPage.Briefing, _ items: [DecisionsPage.Briefing.Item], waiting: [DecisionsPage.Briefing.Item]) {
            for (index, entry) in items.enumerated() {
                let later = Array(items[(index + 1)...] + waiting)
                if fitsDecisions(decisions.text(including: decisionsShown + [entry], leftOut: decisionsLeft + later)) { decisionsShown.append(entry) } else { decisionsLeft.append(entry) }
            }
            let text = decisions.text(including: decisionsShown, leftOut: decisionsLeft + waiting)
            if fitsDecisions(text) { decisionsText = text; decisionsOmitted = decisionsLeft + waiting }
        }
        if let decisions {
            placeDecisions(decisions, decisions.matching, waiting: decisions.others)
            if !decisionsText.isEmpty, let page = decisions.page { shownPages.insert(page.id); sentPages.append(.init(id: page.id, revision: page.revision)) }
            // fix-1: a decision note sent here is delivered: it isn't repeated below, and the
            // manifest lists it (so Forget and Mark outdated reach it in a running turn).
            let sentLines = Set(decisionsText.components(separatedBy: "\n"))
            for item in decisionsShown { if let id = item.note, noteIDs.contains(id), sentLines.contains(item.text) { delivered.insert(id) } }
        }
        // Future must never displace explicit corrections, even old ones under pressure.
        for note in newest where note.corrects != nil {
            corrections.append(line(note))
            if size() <= limit { delivered.insert(note.id) } else { corrections.removeLast() }
        }
        // Keep current work alongside the plan whenever it fits.
        if let first = newest.first, !delivered.contains(first.id) {
            recent.append(line(first))
            if size() <= limit { delivered.insert(first.id) } else { recent.removeAll() }
        }
        let plans = future.filter { $0.librarySection == .shared && $0.title == AlexandriaAgentWrite.futureTitle && !ProjectMemory.isOutdated($0) }
        if !plans.isEmpty {
            reserved = [FutureBriefing.complete(plans)]
            if size() <= limit {
                for page in plans { shownPages.insert(page.id); sentPages.append(.init(id: page.id, revision: page.revision)) }
            } else {
                // Never silently drop an oversized plan or present an excerpt as complete.
                reserved = [FutureBriefing.incomplete(plans)]
                if size() > limit { saveGuidance = FutureBriefing.compactSaveGuidance }
            }
        }
        for page in pinned where !ProjectMemory.isOutdated(page) {
            pages.append(pageEntry(page, label: "Pinned page", limit: pinnedExcerpt))
            if size() <= limit { shownPages.insert(page.id); sentPages.append(.init(id: page.id, revision: page.revision)) } else { pages.removeLast() }
        }
        var taken = 0
        for page in recalled where !ProjectMemory.isOutdated(page) && taken < recalledLimit && !shownPages.contains(page.id) && !delivered.contains(page.id) {
            if let passage = passages?[page.id] {
                let statement = ProjectMemory.statementLabel(page).map { " · " + $0 } ?? ""
                matches.append("Matches this request: \(page.title) \u{00B7} ID \(page.id.uuidString) \u{00B7} revision \(page.revision)\(statement)\n" + passage)
            } else {
                matches.append(pageEntry(page, label: "Matches this request", limit: recalledExcerpt))
            }
            guard size() <= limit else { matches.removeLast(); continue }
            // Only a saved note's page can be forgotten or corrected while a turn is running.
            if passages?[page.id] != nil, ProjectMemory.isRecord(page) { pageEntries.append((page.id, matches.last!)) }
            taken += 1; shownPages.insert(page.id); sentPages.append(.init(id: page.id, revision: page.revision))
            // A note and its own Alexandria page share an ID: the page now carries that note.
            if noteIDs.contains(page.id) { delivered.insert(page.id) }
        }
        // Standing decisions get up to half of what is left, so routine notes can never push them out.
        let standingLimit = size() + max(0, limit - size()) / 2
        for note in newest where ["decision", "preference"].contains(note.kind) && !delivered.contains(note.id) {
            standing.append(line(note))
            if size() <= standingLimit { delivered.insert(note.id) } else { standing.removeLast() }
        }
        // memory-part1: then the decisions page's other entries, in the space that is left: after
        // saved decisions and preferences (a teammate's own call never loses its place to a page
        // entry this message isn't about), before routine notes.
        if let decisions, !decisionsText.isEmpty { placeDecisions(decisions, decisions.others, waiting: []) }
        for note in newest where !delivered.contains(note.id) {
            recent.append(line(note))
            guard size() <= limit else { recent.removeLast(); break }
            delivered.insert(note.id)
        }
        let omitted = notes.count - delivered.count
        let finalNotice = omitted > 0 ? notice(omitted) : nil
        var added: [String] = []
        for (index, extra) in extras.enumerated() where !extra.isEmpty && measure(notice: finalNotice, added: added + [extra]) <= limit {
            added.append(extra); addedKeys.append(index)
        }
        let sentNotes = newest.map(\.id).filter(delivered.contains)
        let text = assemble(notice: finalNotice, added: added)
        let parts = assembleParts(notice: finalNotice, added: added)
        let omission = decisionsText.isEmpty ? nil : decisions?.omission(decisionsOmitted)
        let omissions = [omission].compactMap { $0 }.filter { decisionsText.components(separatedBy: "\n").contains($0.line) }
        return Choice(selection: (text, MemoryManifest(notes: sentNotes, pages: sentPages, omittedNotes: omitted, extras: reserved.count + added.count), omissions),
                      pageEntries: pageEntries, parts: parts)
    }

    /// Recently sent passage entries of saved notes' pages, by page ID (memory-part1), so Forget
    /// and Mark outdated can remove exactly what a running turn carries.
    nonisolated(unsafe) private static var sentPassages: [(id: UUID, entry: String)] = []
    private static func rememberPageEntry(_ id: UUID, _ entry: String) {
        guard !sentPassages.contains(where: { $0.id == id && $0.entry == entry }) else { return }
        sentPassages.append((id, entry))
        if sentPassages.count > 200 { sentPassages.removeFirst(sentPassages.count - 200) }
    }
    static func sentPageEntries(_ id: UUID) -> [String] { sentPassages.filter { $0.id == id }.map(\.entry) }

    /// One labelled piece of a capsule (lean-briefing-1). Joined with "\n", a capsule's parts
    /// are exactly its text.
    struct Part: Equatable {
        var key: String
        var text: String
        var always: Bool
    }
    /// The parts of recently selected capsules, by their exact text, so the store can send
    /// them along without a second selection. A text not found here travels whole, as today.
    nonisolated(unsafe) private static var recentParts: [(text: String, parts: [Part])] = []
    private static func remember(_ text: String, parts: [Part]) {
        guard parts.map(\.text).joined(separator: "\n") == text else { return }
        recentParts.removeAll { $0.text == text }
        recentParts.append((text, parts))
        if recentParts.count > 8 { recentParts.removeFirst(recentParts.count - 8) }
    }
    static func parts(for text: String) -> [Part]? { recentParts.last { $0.text == text }?.parts }
    /// The payload form NativeRoom reads ("projectMemoryParts").
    static func payload(for text: String) -> [[String: String]] {
        (parts(for: text) ?? []).map { ["key": $0.key, "text": $0.text, "always": $0.always ? "1" : "0"] }
    }
}
