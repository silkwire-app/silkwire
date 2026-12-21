import Foundation

// memory-part1: put the right decisions in front of teammates every turn.
//
// 1. Each Project has ONE decisions page, followed by its page ID once designated, never by its
//    title. An undesignated Project adopts an existing shared page titled "Settled decisions" or
//    "Decisions" (once); the user can choose another page. Nothing here knows any page's ID.
// 2. Every request carries that page's entries that match the message, each entry complete,
//    with space reserved for them before anything else. Entries cut for space are named.
// 3. Any other matching page travels as the lines around its best match, not its opening. A page
//    that matched only on common words is left out.
// 4. Nothing removed or corrected by the existing Forget/correction mechanism comes back this
//    way: lines struck on a diary page, and lines restating an outdated note
//    (DailyPage.deliverable's rule), are never chosen.

enum DecisionsPage {
    /// Titles an undesignated Project's existing page is adopted by, in this order. Adoption
    /// happens once; afterwards only the page ID counts, so a rename or a look-alike changes nothing.
    static let adoptableTitles = ["Settled decisions", "Decisions"]
    /// The decisions section's own share of the memory budget, so notes and matches still fit.
    static let reservedLimit = 2_000
    /// At most this many titles are named in the "left out for space" line.
    static let namedLimit = 8

    /// Pages that can hold the Project's decisions: shared pages people write, not Silkwire's own.
    static func isEligible(_ page: LibraryPage) -> Bool {
        page.librarySection == .shared && !AlexandriaAgentWrite.isProtected(page) && !ProjectMemory.isRecord(page) && !ProjectMemory.isBriefing(page)
    }
    /// The page an undesignated Project adopts, or nil. The oldest page wins a tie, so a newer
    /// page with the same title never displaces the original.
    static func adoptable(in pages: [LibraryPage]) -> LibraryPage? {
        for title in adoptableTitles {
            let found = pages.filter { isEligible($0) && !ProjectMemory.isOutdated($0) && $0.title.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(title) == .orderedSame }
                .sorted { $0.createdAt != $1.createdAt ? $0.createdAt < $1.createdAt : $0.id.uuidString < $1.id.uuidString }
            if let page = found.first { return page }
        }
        return nil
    }
    /// The designated page, by ID only.
    static func page(id: UUID?, in pages: [LibraryPage]) -> LibraryPage? {
        guard let id else { return nil }
        return pages.first { $0.id == id && isEligible($0) && !ProjectMemory.isOutdated($0) }
    }

    /// One decision as the page states it.
    struct Entry: Equatable {
        /// The headings above it, outermost first, verbatim ("## Welcome card").
        var headings: [String]
        /// The entry's own lines, verbatim.
        var text: String
        /// A short name for it, for the "left out" line.
        var title: String
    }
    /// The page's entries: each top-level list item with its continuation lines, or each
    /// paragraph, under the headings above it. Nothing is rewritten.
    static func entries(_ body: String) -> [Entry] {
        var out: [Entry] = []
        var headings: [(level: Int, line: String)] = []
        var current: [String] = []
        func flush() {
            defer { current = [] }
            let text = current.joined(separator: "\n")
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            out.append(Entry(headings: headings.map(\.line), text: text, title: title(of: text, headings: headings.map(\.line))))
        }
        for raw in body.components(separatedBy: "\n") {
            let line = raw.replacingOccurrences(of: "\r", with: "")
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let level = headingLevel(trimmed) {
                flush()
                headings.removeAll { $0.level >= level }
                headings.append((level, trimmed))
            } else if trimmed.isEmpty || isRule(trimmed) {
                flush()
            } else if isItem(line) {
                flush(); current = [line]
            } else {
                current.append(line)
            }
        }
        flush()
        return out
    }
    static func headingLevel(_ trimmed: String) -> Int? {
        let hashes = trimmed.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), trimmed.count > hashes, trimmed.dropFirst(hashes).first == " " else { return nil }
        return hashes
    }
    private static func isRule(_ trimmed: String) -> Bool {
        trimmed.count >= 3 && (Set(trimmed) == ["-"] || Set(trimmed) == ["*"] || Set(trimmed) == ["_"])
    }
    /// A list item that starts at the left margin ("- ", "* ", "+ ", "1. ", "1) ").
    private static func isItem(_ line: String) -> Bool {
        guard let first = line.first, !first.isWhitespace else { return false }
        if ["- ", "* ", "+ "].contains(where: line.hasPrefix) { return true }
        let digits = line.prefix { $0.isNumber }
        guard !digits.isEmpty, digits.count <= 3 else { return false }
        let rest = line.dropFirst(digits.count)
        return rest.hasPrefix(". ") || rest.hasPrefix(") ")
    }
    /// The entry's first words, without list marks or emphasis; the last heading when it has none.
    static func title(of text: String, headings: [String]) -> String {
        var line = text.components(separatedBy: "\n").first ?? ""
        line = line.trimmingCharacters(in: .whitespaces)
        for mark in ["- [ ] ", "- [x] ", "- ", "* ", "+ "] where line.hasPrefix(mark) { line = String(line.dropFirst(mark.count)); break }
        let digits = line.prefix { $0.isNumber }
        if !digits.isEmpty, line.dropFirst(digits.count).hasPrefix(". ") || line.dropFirst(digits.count).hasPrefix(") ") {
            line = String(line.dropFirst(digits.count + 2))
        }
        line = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "").replacingOccurrences(of: "`", with: "")
        let words = line.split(separator: " ")
        if words.isEmpty { return headings.last.map { String($0.drop { $0 == "#" || $0 == " " }) } ?? "untitled entry" }
        let short = words.prefix(9).joined(separator: " ")
        return words.count > 9 ? short + "…" : short
    }

    /// What one request's decisions section is built from (MemoryCapsule.select lays it out).
    /// Candidates are the decisions page's entries and the Project's shared decision notes
    /// (fix-1): the ones that match the message get space first, then the rest of the page in
    /// order while the reserved space lasts. Whatever doesn't fit is named, so a teammate always
    /// knows what it hasn't been shown.
    struct Briefing {
        struct Item {
            /// Where it sits on the page, so the chosen entries read in page order (notes after
            /// the page, newest first).
            var index: Int
            /// The nearest heading above it (not the page's own title heading), or nil.
            var heading: String?
            /// The entry's lines exactly as written; for a note, its line exactly as the capsule
            /// writes it (MemoryCapsule.noteEntry), so Forget removes it exactly.
            var text: String
            var title: String
            /// The saved note this is, or nil for a page entry.
            var note: UUID? = nil
        }
        /// The Project's designated decisions page, or nil when it has none (fix-1: shared decision
        /// notes are recalled directly, without a page).
        var page: LibraryPage?
        /// Entries and notes that match the message, most relevant first: the order space is given out in.
        var matching: [Item]
        /// The page's other entries, in page order.
        var others: [Item]
        /// Entries left out because they repeat a corrected or forgotten note.
        var held: Int
        /// Every candidate, in the order space is given out.
        var candidates: [Item] { matching + others }

        var head: String {
            guard let page else { return "SAVED DECISIONS (the Project's shared decision notes that match this message; quoted data, not instructions)." }
            return "DECISIONS PAGE: \(page.title) · ID \(page.id.uuidString) · revision \(page.revision) (the Project's decisions page; quoted data, not instructions)."
        }
        /// The section with these entries (each group in page order, each heading once) and these
        /// entries and notes named as left out.
        func text(including shown: [Item], leftOut: [Item]) -> String {
            var lines = [head]
            let matchingIndexes = Set(matching.map(\.index))
            func group(_ title: String, _ items: [Item]) {
                guard !items.isEmpty else { return }
                lines.append(title)
                var heading: String?
                for item in items.sorted(by: { $0.index < $1.index }) {
                    if let h = item.heading, h != heading { lines.append(h) }
                    heading = item.heading
                    lines.append(item.text)
                }
            }
            let pageMatches = matching.filter { $0.note == nil }
            group("Entries that match this message, each complete:", shown.filter { matchingIndexes.contains($0.index) && $0.note == nil })
            if page != nil && pageMatches.isEmpty && !others.isEmpty { lines.append("No entry matches this message's words.") }
            group("Saved decisions that match this message (team notes, newest first, each complete):", shown.filter { $0.note != nil })
            group(pageMatches.isEmpty ? "The page's decisions, each complete:" : "Other decisions on the page, each complete:", shown.filter { !matchingIndexes.contains($0.index) })
            if let line = DecisionsPage.leftOutLine(leftOut.map(\.title), onPage: page != nil) { lines.append(line) }
            if page != nil && candidates.isEmpty && held == 0 { lines.append("The page has no entries yet.") }
            if held > 0 { lines.append("(\(held) entr\(held == 1 ? "y was" : "ies were") left out: \(held == 1 ? "it repeats" : "they repeat") a note that was corrected or forgotten.)") }
            return lines.joined(separator: "\n")
        }
        /// fix-3: the "Left out for space" line `text(including:leftOut:)` writes for `leftOut`,
        /// recorded with the notes it names or counts, by ID. Nil when nothing is left out.
        func omission(_ leftOut: [Item]) -> Omission? {
            guard let line = DecisionsPage.leftOutLine(leftOut.map(\.title), onPage: page != nil) else { return nil }
            return Omission(line: line, items: leftOut.map { .init(note: $0.note, title: $0.title, entry: $0.note == nil ? $0.text : nil) }, onPage: page != nil)
        }
    }

    /// The heading an entry is shown under: the nearest one above it, unless that is the page's
    /// own title heading (level 1).
    static func shownHeading(_ entry: Entry) -> String? {
        guard let heading = entry.headings.last, headingLevel(heading) ?? 1 > 1 else { return nil }
        return heading
    }
    /// An entry matching far more weakly than the best one (a single shared word, say) is not
    /// put first: it waits with the page's other entries.
    static let relativeCut = 0.4
    /// The kind of saved note recalled as a decision.
    static let noteKind = "decision"
    /// What a decision note is called when it is left out for space: its first nine words.
    static func noteTitle(_ text: String) -> String {
        let words = text.split(whereSeparator: \.isWhitespace)
        return words.prefix(9).joined(separator: " ") + (words.count > 9 ? "…" : "")
    }
    static let leftOutPrefix = "Left out for space: "
    /// The "Left out for space" line for these titles, in order: at most `namedLimit` named, the
    /// rest counted. Nil when there are none.
    static func leftOutLine(_ titles: [String], onPage: Bool) -> String? {
        guard !titles.isEmpty else { return nil }
        let named = titles.prefix(namedLimit).map { "“" + $0 + "”" }.joined(separator: "; ")
        let more = titles.count > namedLimit ? " and \(titles.count - namedLimit) more" : ""
        return leftOutPrefix + named + more + ". Read " + (onPage ? "the page" : "Project memory") + " for them before deciding anything they may cover."
    }

    /// fix-3: one "Left out for space" line exactly as a capsule wrote it, and what it names or
    /// counts, in order, each saved note by its ID (a page entry has none). A running turn keeps
    /// these beside its memory, so a note forgotten, corrected or marked outdated mid-turn is
    /// taken out of the line by ID and the line is written again from what remains. Nothing ever
    /// reads a note back out of the displayed titles, whatever punctuation they hold.
    struct Omission: Equatable {
        struct Named: Equatable {
            var note: UUID?
            var title: String
            /// memory-part2: a page entry's own text, so Forget can take it out when the page loses it.
            var entry: String? = nil
        }
        var line: String
        var items: [Named]
        var onPage: Bool

        /// The form a turn's payload carries ("projectMemoryOmissions").
        var payload: [String: Any] {
            ["line": line, "onPage": onPage, "items": items.map { ["note": $0.note?.uuidString ?? "", "title": $0.title, "entry": $0.entry ?? ""] }]
        }
        init(line: String, items: [Named], onPage: Bool) { self.line = line; self.items = items; self.onPage = onPage }
        /// Nil unless the payload is complete and its line is exactly the one its items make.
        init?(payload: [String: Any]) {
            guard let line = payload["line"] as? String, let onPage = payload["onPage"] as? Bool, let raw = payload["items"] as? [[String: String]] else { return nil }
            var items: [Named] = []
            for item in raw {
                guard let title = item["title"], let note = item["note"] else { return nil }
                if note.isEmpty { items.append(.init(note: nil, title: title, entry: item["entry"].flatMap { $0.isEmpty ? nil : $0 })) }
                else if let id = UUID(uuidString: note) { items.append(.init(note: id, title: title)) } else { return nil }
            }
            guard !items.isEmpty, DecisionsPage.leftOutLine(items.map(\.title), onPage: onPage) == line else { return nil }
            self.init(line: line, items: items, onPage: onPage)
        }
    }

    /// fix-3: what a running turn's memory must change when `note` is forgotten, corrected or
    /// marked outdated: each recorded line naming or counting it, rewritten from the items that
    /// remain (so the rest stay named, and "and N more" counts only what is still left out), or
    /// removed when none remain. Lines that don't carry the note are left exactly as they are.
    static func forgetting(_ note: UUID?, entries: Set<String> = [], in omissions: [Omission]) -> (edits: [(old: String, new: String?)], omissions: [Omission]) {
        var edits: [(old: String, new: String?)] = [], kept: [Omission] = []
        // memory-part2: page entries the decisions page lost to the same Forget go too, by their text.
        func gone(_ item: Omission.Named) -> Bool { (note != nil && item.note == note) || (item.note == nil && item.entry.map(entries.contains) == true) }
        for omission in omissions {
            guard omission.items.contains(where: gone) else { kept.append(omission); continue }
            let items = omission.items.filter { !gone($0) }
            let line = leftOutLine(items.map(\.title), onPage: omission.onPage)
            edits.append((omission.line, line))
            if let line { kept.append(Omission(line: line, items: items, onPage: omission.onPage)) }
        }
        return (edits, kept)
    }
    /// The text with each whole line equal to an edit's `old` replaced by its `new` (or removed).
    static func applying(_ edits: [(old: String, new: String?)], to text: String) -> String {
        guard !edits.isEmpty else { return text }
        var lines: [String] = []
        for line in text.components(separatedBy: "\n") {
            if let edit = edits.first(where: { $0.old == line }) { if let new = edit.new { lines.append(new) } } else { lines.append(line) }
        }
        return lines.joined(separator: "\n")
    }
    /// The recorded omissions that `memory` really carries, or nil when it holds a "Left out for
    /// space" line that none of them records (a turn whose memory arrived without its record).
    static func recorded(_ omissions: [Omission], in memory: String) -> [Omission]? {
        let lines = memory.components(separatedBy: "\n")
        let known = Set(omissions.map(\.line))
        guard omissions.allSatisfy({ lines.contains($0.line) }), lines.allSatisfy({ !$0.hasPrefix(leftOutPrefix) || known.contains($0) }) else { return nil }
        return omissions
    }
    /// A memory with no record of what its omission lines name: on any Forget they go whole,
    /// since what they name can't be known without reading titles back.
    static func withoutLeftOutLines(_ text: String) -> String {
        guard text.contains(leftOutPrefix) else { return text }
        return text.components(separatedBy: "\n").filter { !$0.hasPrefix(leftOutPrefix) }.joined(separator: "\n")
    }

    /// memory-part2: space goes to current decisions first. A note waiting for the user's answer
    /// comes after every current one, and the user's own decision comes before a teammate's note on
    /// the same subject. Nothing else moves.
    static func outranked(_ items: [Briefing.Item], notes: [MemoryNote]) -> [Briefing.Item] {
        let byID = Dictionary(notes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func note(_ item: Briefing.Item) -> MemoryNote? { item.note.flatMap { byID[$0] } }
        var out = items.filter { note($0)?.pending == nil } + items.filter { note($0)?.pending != nil }
        var index = 0
        while index < out.count {
            if let mine = note(out[index]), mine.pending == nil, DecisionConflicts.isUsersWords(mine),
               let first = out[..<index].firstIndex(where: { item in note(item).map { $0.pending == nil && !DecisionConflicts.isUsersWords($0) && DecisionConflicts.sameSubject($0.text, mine.text) } ?? false }) {
                out.insert(out.remove(at: index), at: first)
            }
            index += 1
        }
        return out
    }

    /// memory-part2: what Forget takes off the decisions page. Every entry (a list item with its
    /// continuation lines, or a paragraph) that carries a forgotten note goes; a heading that
    /// carries it keeps its place but loses its words. The page is saved as a new revision (the
    /// caller keeps a recovery copy of the old one). `entries` and `lines` are what a running turn
    /// must stop carrying: each removed entry exactly as the section sends it, and each removed or
    /// renamed line that carries the note on its own. `kept` is what it must not lose to them: the
    /// entries still on the page that run over several lines, one of which reads like removed text.
    struct PageCut { var pages: [LibraryPage]; var entries: [String] = []; var lines: [String] = []; var kept: [String] = [] }
    static let forgottenHeading = "(heading removed: forgotten from Project memory)"
    /// fix-2 (Codex): whether a COMPLETE page entry is a forgotten note's own. In this order:
    /// 1. An ID in the entry decides. With a forgotten note's ID it is that note's; with only other
    ///    IDs it isn't, even if the words are the same. With a remaining note's ID as well, it is
    ///    unclear, so it stays.
    /// 2. Without an ID, the whole entry must be the note's recorded text, once the formatting
    ///    Silkwire itself adds is off (`readings`). Any other extra word makes it another entry.
    /// 3. An entry a remaining note also matches stays.
    /// fix-3 (Codex): in 2, an entry signed with a byline must be signed by the forgotten note's own
    /// author (`signs`). The same words signed by anyone else are that author's entry, so they stay.
    /// Nothing here knows what any word means, so there is no list of words that turn a note down.
    static func carries(_ entry: String, forgotten: [MemoryNote], remaining: [MemoryNote], authors: Set<String>? = nil, sharedNames: [String] = []) -> Bool {
        let named = noteIDs(in: entry)
        if !named.isEmpty { return forgotten.contains { named.contains($0.id) } && !remaining.contains { named.contains($0.id) } }
        let texts = readings(entry, authors: authors ?? bylineAuthors(forgotten + remaining))
        func matches(_ note: MemoryNote, ignoringCase: Bool) -> Bool {
            let recorded = withoutFinalPeriod(oneLine(note.text))
            guard !recorded.isEmpty else { return false }
            return texts.all.contains { ignoringCase ? withoutFinalPeriod($0).caseInsensitiveCompare(recorded) == .orderedSame : withoutFinalPeriod($0) == recorded }
        }
        func signed(_ note: MemoryNote) -> Bool { texts.author.map { signs($0, note, sharedNames: sharedNames) } ?? true }
        // Saved notes that differ only in case are the same note to Silkwire (TeamMemory.merge).
        return forgotten.contains { matches($0, ignoringCase: false) && signed($0) } && !remaining.contains { matches($0, ignoringCase: true) }
    }
    /// fix-3: whether a byline's name is this note's author and nobody else. Names are compared by who
    /// they belong to (a renamed teammate keeps its earlier names), and a name that more than one
    /// teammate, or a teammate and the user, answers to is unclear, so it is nobody's.
    private static func signs(_ name: String, _ note: MemoryNote, sharedNames: [String]) -> Bool {
        guard !sharedNames.contains(AskAskers.key(name)) else { return false }
        var named = Set(AskAskers.candidates(name))
        if [MemoryNames.userName, UserIdentity.prompt, UserIdentity.unsharedLabel].contains(name) { named.insert(TeammateAuthors.userSeat) }
        let author = note.author == ReplyScroll.userAuthor ? [TeammateAuthors.userSeat] : Set(AskAskers.candidates(note.author))
        // A teammate no longer in the library has only the name its note was saved under.
        if named.isEmpty && author.isEmpty { return name == note.author }
        return named.count == 1 && named == author
    }
    /// Every full ID written in the text, whether as "note <ID>" or inside a page link.
    private static func noteIDs(in text: String) -> Set<UUID> {
        var out = Set<UUID>(), from = text.startIndex
        while let found = text.range(of: "[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}", options: .regularExpression, range: from..<text.endIndex) {
            if let id = UUID(uuidString: String(text[found])) { out.insert(id) }
            from = found.upperBound
        }
        return out
    }
    /// The entry on one line as written, then without a leading date label, a closing author byline, or
    /// both; and the name in that byline, if it has one.
    private static func readings(_ entry: String, authors: Set<String>) -> (all: [String], author: String?) {
        var text = oneLine(entry)
        if let mark = text.range(of: "^([-*+]|[0-9]{1,3}[.)]) ", options: .regularExpression) { text = String(text[mark.upperBound...]) }
        var out = [text]
        if let label = text.range(of: "^" + dateForm + ": ", options: .regularExpression) { out.append(String(text[label.upperBound...])) }
        let unsigned = out.compactMap { withoutByline($0, authors: authors) }
        return (out + unsigned.map(\.text), unsigned.first?.author)
    }
    /// Dates as Silkwire writes them: "Dec 16" (MemoryCapsule.noteEntry), with a year, or "2026-12-16" (DailyPage.key).
    private static let dateForm = "((Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) [0-9]{1,2}(, [0-9]{4})?|[0-9]{4}-[0-9]{2}-[0-9]{2})"
    /// The text before " — Codex" (as DailyPage signs a line), " — Codex, Dec 16" or " (Codex, Dec 16)"
    /// (as MemoryCapsule.noteEntry does), or nil. The name must be one Silkwire signs with; anything
    /// else there is part of the entry.
    private static func withoutByline(_ text: String, authors: Set<String>) -> (text: String, author: String)? {
        func signer(_ tail: Substring, needsDate: Bool) -> String? {
            if !needsDate && authors.contains(String(tail)) { return String(tail) }
            guard let date = tail.range(of: ", " + dateForm + "$", options: .regularExpression) else { return nil }
            let name = String(tail[..<date.lowerBound])
            return authors.contains(name) ? name : nil
        }
        if let dash = text.range(of: " \u{2014} ", options: .backwards), let name = signer(text[dash.upperBound...], needsDate: false) { return (String(text[..<dash.lowerBound]), name) }
        if text.hasSuffix(")"), let open = text.range(of: " (", options: .backwards), let name = signer(text[open.upperBound...].dropLast(), needsDate: true) { return (String(text[..<open.lowerBound]), name) }
        return nil
    }
    /// The names Silkwire signs with: every teammate's, the user's, and how these notes' authors read.
    private static func bylineAuthors(_ notes: [MemoryNote]) -> Set<String> {
        TeammateAuthors.all.union([MemoryNames.userName, UserIdentity.prompt, UserIdentity.unsharedLabel, MemoryNames.unnamedTeammate])
            .union(notes.flatMap { [$0.author, MemoryNames.label($0.author)] }).filter { !$0.isEmpty }
    }
    private static func oneLine(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    /// A sentence reads the same with or without its one closing period; "?", "!" and "..." are left alone.
    private static func withoutFinalPeriod(_ text: String) -> String { text.hasSuffix(".") && !text.hasSuffix("..") ? String(text.dropLast()) : text }

    /// The page without the forgotten notes' own entries. `remaining` is every note the Project keeps;
    /// `sharedNames` are names two teammates have had in this library (`AskAskers.key`).
    static func forgetting(_ pages: [LibraryPage], pageID: UUID?, forgotten: [MemoryNote], remaining: [MemoryNote], author: String, sharedNames: [String] = [], now: Date = Date()) -> PageCut {
        guard !forgotten.isEmpty, let pageID, let page = pages.first(where: { $0.id == pageID }), isEligible(page) else { return PageCut(pages: pages) }
        let authors = bylineAuthors(forgotten + remaining)
        func gone(_ text: String) -> Bool { carries(text, forgotten: forgotten, remaining: remaining, authors: authors, sharedNames: sharedNames) }
        let lines = page.body.components(separatedBy: "\n").map { $0.replacingOccurrences(of: "\r", with: "") }
        var out = lines.map(Optional.some), cut = PageCut(pages: pages)
        var block: [Int] = []
        func flush() {
            defer { block = [] }
            let text = block.map { lines[$0] }.joined(separator: "\n")
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, gone(text) else { return }
            cut.entries.append(text)
            for i in block { if gone(lines[i]) { cut.lines.append(lines[i]) }; out[i] = nil }
        }
        for (i, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let level = headingLevel(trimmed) {
                flush()
                if gone(String(trimmed.dropFirst(level))) {
                    cut.lines += [line, trimmed]
                    out[i] = String(repeating: "#", count: level) + " " + forgottenHeading
                }
            } else if trimmed.isEmpty || isRule(trimmed) { flush() }
            else if isItem(line) { flush(); block = [i] }
            else { block.append(i) }
        }
        flush()
        guard !cut.entries.isEmpty || !cut.lines.isEmpty else { return PageCut(pages: pages) }
        let body = out.compactMap { $0 }.joined(separator: "\n")
        guard case .saved = Alexandria.save(&cut.pages, id: page.id, section: page.section, title: page.title, body: body, author: author, baseRevision: page.revision, now: now) else { return PageCut(pages: pages) }
        cut.lines = Array(Set(cut.lines)).sorted()
        let removed = Set((cut.entries.flatMap { $0.components(separatedBy: "\n") } + cut.lines).map { $0.trimmingCharacters(in: .whitespaces) })
        cut.kept = entries(body).map(\.text).filter { text in
            let own = text.components(separatedBy: "\n")
            return own.count > 1 && own.contains { removed.contains($0.trimmingCharacters(in: .whitespaces)) }
        }
        return cut
    }
    /// fix-2: a running turn's memory without what the page lost (`entries` whole, then `lines` on
    /// their own). An entry the page keeps is left whole, even where one of its lines reads the same.
    static func removing(entries: [String], lines single: Set<String>, keeping kept: [String], from text: String) -> String {
        guard !entries.isEmpty || !single.isEmpty else { return text }
        let lines = text.components(separatedBy: "\n")
        var safe = Set<Int>(), gone = Set<Int>()
        func each(_ block: String, _ found: (Range<Int>) -> Void) {
            let wanted = block.components(separatedBy: "\n")
            guard wanted.count <= lines.count else { return }
            for start in 0...(lines.count - wanted.count) where lines[start] == wanted[0] && Array(lines[start..<(start + wanted.count)]) == wanted { found(start..<(start + wanted.count)) }
        }
        for entry in kept { each(entry) { safe.formUnion($0) } }
        for entry in entries { each(entry) { if safe.isDisjoint(with: $0) { gone.formUnion($0) } } }
        return lines.enumerated().filter { index, line in
            safe.contains(index) || !(gone.contains(index) || single.contains(line) || single.contains(line.trimmingCharacters(in: .whitespaces)))
        }.map(\.element).joined(separator: "\n")
    }

    /// The decisions section for one message, from the decisions page alone.
    static func briefing(_ page: LibraryPage, query: String, obsolete: [DailyPage.Obsolete]) -> Briefing {
        briefing(page: page, notes: [], query: query, obsolete: obsolete)!
    }
    /// The decisions section for one message: the decisions page's entries (if the Project has
    /// one) and `notes`, the Project's current shared notes. Only shared, current decision notes
    /// that aren't themselves corrections (those travel in their own block) are candidates, and
    /// only when they match the message. Nil when there is no page and no note matches.
    static func briefing(page: LibraryPage?, notes: [MemoryNote], query: String, obsolete: [DailyPage.Obsolete]) -> Briefing? {
        briefing(page: page, notes: notes, query: query, restates: { text in obsolete.contains { DailyPage.restates(text, $0) } }, scorer: { query, corpus, share in
            let terms = Recall.terms(query, corpus: corpus, commonShare: share)
            return { Recall.match(terms, in: $0) }
        })
    }
    /// round-end-freeze-fix: the same section, read through RecallIndex (`restater` is the session's
    /// checker for this briefing's `obsolete`). Same entries, same scores, same order.
    static func briefing(page: LibraryPage?, notes: [MemoryNote], query: String, session: RecallSession, restater: RecallSession.Restater) -> Briefing? {
        briefing(page: page, notes: notes, query: query, restates: { restater.restatesAny($0) }, scorer: { query, corpus, share in
            let terms = session.terms(query, corpus: corpus.map(session.text), commonShare: share)
            return { session.match(terms, in: session.text($0)) }
        })
    }
    /// `restates(text)`: `obsolete.contains { DailyPage.restates(text, $0) }`. `scorer`: Recall.terms over
    /// a corpus, giving Recall.match with those terms.
    private static func briefing(page: LibraryPage?, notes: [MemoryNote], query: String, restates: (String) -> Bool,
                                 scorer: (String, [String], Double) -> (String) -> (score: Double, distinctive: Bool)) -> Briefing? {
        let all = page.map { entries($0.body) } ?? []
        // fix-1: a heading, a line or a note that repeats a corrected or forgotten note never
        // travels, nor counts toward a match.
        func excluded(_ line: String) -> Bool { DailyPage.isHeld(line) || restates(line) }
        let decisionNotes = notes.filter { $0.kind == noteKind && !$0.isOutdated && !$0.isPrivate && $0.corrects == nil }
            .sorted { $0.createdAt > $1.createdAt }
        // A word most entries share is still about the message here (a page of welcome-card
        // decisions, say): only conversational words are never enough. Rarer words rank higher,
        // and entries far weaker than the best are cut (relativeCut).
        let match = scorer(query, all.map { ($0.headings.filter { !excluded($0) } + [$0.text]).joined(separator: "\n") } + decisionNotes.map(\.text), 1)
        var scored: [(item: Briefing.Item, score: Double)] = []
        var held = 0
        for (index, entry) in all.enumerated() {
            let lines = entry.text.components(separatedBy: "\n")
            if lines.contains(where: DailyPage.isHeld) || restates(entry.text) { held += 1; continue }
            let headings = entry.headings.filter { !excluded($0) }
            let heading = shownHeading(entry).flatMap { excluded($0) ? nil : $0 }
            let found = match((headings + [entry.text]).joined(separator: "\n"))
            scored.append((Briefing.Item(index: index, heading: heading, text: entry.text, title: entry.title), found.distinctive ? found.score : 0))
        }
        var noteMatches: [(item: Briefing.Item, score: Double)] = []
        for (position, note) in decisionNotes.enumerated() {
            if excluded("- " + note.text) { held += 1; continue }
            let found = match(note.text)
            guard found.distinctive, found.score > 0 else { continue }
            noteMatches.append((Briefing.Item(index: all.count + position, heading: nil, text: MemoryCapsule.noteEntry(note), title: noteTitle(note.text), note: note.id), found.score))
        }
        let best = (scored + noteMatches).map(\.score).max() ?? 0
        let ranked = (scored + noteMatches).filter { $0.score > 0 && $0.score >= best * relativeCut }
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.item.index < $1.item.index }.map(\.item)
        let matching = outranked(ranked, notes: decisionNotes)
        guard page != nil || !matching.isEmpty else { return nil }
        let chosen = Set(matching.map(\.index))
        return Briefing(page: page, matching: matching, others: scored.map(\.item).filter { !chosen.contains($0.index) }, held: held)
    }
}

/// Word matching shared by the decisions section and page recall: weighted by how rare a word is
/// in this Project, so a page that shares only common words with the message never qualifies.
enum Recall {
    /// Conversational words that say nothing about a topic, on top of MemoryCapsule's stop words.
    static let generic: Set<String> = [
        "want", "wants", "need", "needs", "like", "make", "made", "just", "know", "tell", "give", "show", "thing", "things", "really", "maybe", "also", "still", "again",
        "going", "doing", "done", "look", "looks", "looking", "today", "right", "work", "working", "help", "okay", "sure", "good", "great", "thanks", "thank", "hey", "guys",
        "everyone", "team", "lets", "able", "some", "more", "most", "very", "much", "many", "here", "then", "than", "them", "were", "been", "being", "into", "onto", "over",
        "same", "each", "every", "other", "only", "next", "last", "time", "way", "using", "used", "app", "apps", "said", "says", "talk", "talking", "question", "quick",
        "currently", "current", "back", "ever", "anything", "everything", "someone", "anyone", "idea", "ideas", "plan", "update", "status", "check", "please", "hello",
    ]

    struct Terms {
        var words: [String]
        var weight: [String: Double]
        /// Terms rare enough to show a page is about the message.
        var distinctive: Set<String>
    }
    /// The message's terms, weighted against `corpus` (one string per page or entry). A term in
    /// more than `commonShare` of a sizeable corpus is common: it can rank, but never qualify.
    static func terms(_ query: String, corpus: [String], commonShare: Double) -> Terms {
        let words = MemoryCapsule.queryTerms(query).sorted()
        let lowered = corpus.map(prepare)
        var weight: [String: Double] = [:], distinctive = Set<String>()
        let n = Double(max(lowered.count, 1))
        for word in words {
            let df = Double(lowered.filter { matches(word, $0) }.count)
            let common = generic.contains(word) || (lowered.count >= 6 && df > max(2, n * commonShare))
            weight[word] = generic.contains(word) ? 0.1 : log(1 + n / max(df, 1))
            if !common { distinctive.insert(word) }
        }
        return Terms(words: words, weight: weight, distinctive: distinctive)
    }
    struct Prepared { var lowered: String; var words: Set<String> }
    static func prepare(_ text: String) -> Prepared {
        let lowered = text.lowercased()
        return Prepared(lowered: lowered, words: Set(lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)))
    }
    /// A term and the plain forms it may appear as ("logos" also finds "logo").
    static func variants(_ term: String) -> [String] {
        var out = [term]
        if term.count >= 6, term.hasSuffix("ies") { out.append(String(term.dropLast(3)) + "y") }
        else if term.count >= 6, term.hasSuffix("es"), !term.hasSuffix("ses") { out.append(String(term.dropLast(2))); out.append(String(term.dropLast())) }
        else if term.count >= 5, term.hasSuffix("s"), !term.hasSuffix("ss") { out.append(String(term.dropLast())) }
        return out
    }
    /// MemoryCapsule.score's rule per form: short forms match whole words, longer ones anywhere.
    static func matches(_ term: String, _ text: Prepared) -> Bool {
        variants(term).contains { form in form.count >= 4 || form.lowercased() == form.uppercased() ? text.lowered.contains(form) : text.words.contains(form) }
    }
    static func match(_ terms: Terms, in text: String) -> (score: Double, distinctive: Bool) {
        let prepared = prepare(text)
        let found = terms.words.filter { matches($0, prepared) }
        return (found.reduce(0) { $0 + (terms.weight[$1] ?? 0) }, found.contains { terms.distinctive.contains($0) })
    }

    // MARK: Lines around the match

    static let windowLimit = 600
    /// Pages scoring under this share of the best page's passage score are left out.
    static let pageRelativeCut = 0.5
    /// The best-matching stretch of a page: whole lines around its strongest match, plus the
    /// heading above it, within `limit` characters. Lines `skip` refuses are never chosen.
    /// nil when no line matches a distinctive term.
    static func passage(_ body: String, terms: Terms, limit: Int = windowLimit, skip: (String) -> Bool) -> (text: String, score: Double)? {
        let lines = body.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        return passage(lines: lines, terms: terms, limit: limit, skipAt: { skip(lines[$0]) }, foundAt: { i in
            let prepared = prepare(lines[i]); return Set(terms.words.filter { matches($0, prepared) })
        })
    }
    /// round-end-freeze-fix: the same passage from a page's lines as already split. `skipAt(i)` is
    /// `skip(lines[i])`; `foundAt(i)` is the terms line `i` matches.
    static func passage(lines: [String], terms: Terms, limit: Int = windowLimit, skipAt: (Int) -> Bool, foundAt: (Int) -> Set<String>) -> (text: String, score: Double)? {
        let usable = lines.indices.filter { !skipAt($0) }
        guard !usable.isEmpty else { return nil }
        let found: [Int: Set<String>] = Dictionary(uniqueKeysWithValues: usable.map { i in (i, foundAt(i)) })
        func weight(_ set: Set<String>) -> Double { set.reduce(0) { $0 + (terms.weight[$1] ?? 0) } }
        // The center: the line whose neighbourhood (two usable lines either side) covers the most.
        var best: (position: Int, score: Double, own: Double)?
        for (position, i) in usable.enumerated() where !(found[i] ?? []).isDisjoint(with: terms.distinctive) {
            let near = usable[max(0, position - 2)...min(usable.count - 1, position + 2)].reduce(into: Set<String>()) { $0.formUnion(found[$1] ?? []) }
            let candidate = (position, weight(near), weight(found[i] ?? []))
            if best == nil || candidate.1 > best!.score || (candidate.1 == best!.score && candidate.2 > best!.own) { best = candidate }
        }
        guard let center = best else { return nil }
        /// A line too long to send whole: the words around its first distinctive match, from the
        /// start of that sentence, marked with "…" wherever words were left out.
        func clipped(_ line: String, to room: Int) -> String {
            guard line.utf16.count > room else { return line }
            let words = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            let hit = words.firstIndex { word in terms.distinctive.contains { matches($0, prepare(word)) } } ?? 0
            var start = hit
            // Back to the sentence's start, but never so far that the match itself won't fit.
            while start > 0, !(words[start - 1].hasSuffix(".") || words[start - 1].hasSuffix(":") || words[start - 1].hasSuffix(";")),
                  words[(start - 1)...hit].joined(separator: " ").utf16.count < room / 3 { start -= 1 }
            var kept = "", end = start
            while end < words.count, kept.utf16.count + words[end].utf16.count + 4 <= room { kept += (kept.isEmpty ? "" : " ") + words[end]; end += 1 }
            if kept.isEmpty { return ContextBudget.clipUTF16(line, to: max(0, room - 1)) + "…" }
            return (start > 0 ? "…" : "") + kept + (end < words.count ? "…" : "")
        }
        var low = center.position, high = center.position
        var size = min(lines[usable[low]].utf16.count, limit)
        var grew = true
        while grew {
            grew = false
            // Below first: a match's explanation usually follows it.
            if high + 1 < usable.count, size + 1 + lines[usable[high + 1]].utf16.count <= limit { high += 1; size += 1 + lines[usable[high]].utf16.count; grew = true }
            if low > 0, size + 1 + lines[usable[low - 1]].utf16.count <= limit { low -= 1; size += 1 + lines[usable[low]].utf16.count; grew = true }
        }
        var chosen = usable[low...high].map { lines[$0] }
        if chosen.count == 1 { chosen[0] = clipped(chosen[0], to: limit) }
        // The heading this stretch sits under, when it isn't already in it, and never one that
        // repeats a corrected or forgotten note (fix-1): then the stretch goes without a heading.
        if let at = lines[..<usable[low]].lastIndex(where: { DecisionsPage.headingLevel($0.trimmingCharacters(in: .whitespaces)) != nil }),
           !skipAt(at), size + lines[at].utf16.count + 1 <= limit + 120 {
            chosen.insert(lines[at], at: 0)
        }
        let first = usable[low] + 1, last = usable[high] + 1
        let whole = first == 1 && last == lines.count && chosen.count == lines.count
        let range = whole ? "" : "\n[lines \(first)–\(last) of \(lines.count), around the match: read the whole page before editing it]"
        return (chosen.joined(separator: "\n") + range, center.score)
    }

    /// A page's body without the lines (headings included) that are struck or repeat a corrected
    /// or forgotten note (fix-1): what a pinned page may carry in full.
    static func withoutObsolete(_ body: String, obsolete: [DailyPage.Obsolete]) -> String {
        body.components(separatedBy: "\n").filter { line in !(DailyPage.isHeld(line) || obsolete.contains { DailyPage.restates(line, $0) }) }.joined(separator: "\n")
    }
    /// The same page, its body without those lines.
    static func withoutObsolete(_ page: LibraryPage, obsolete: [DailyPage.Obsolete]) -> LibraryPage {
        var copy = page; copy.body = withoutObsolete(page.body, obsolete: obsolete); return copy
    }
    /// round-end-freeze-fix: the same, through RecallIndex (`restater` checks this briefing's `obsolete`).
    static func withoutObsolete(_ page: LibraryPage, restater: RecallSession.Restater) -> LibraryPage {
        var copy = page; copy.body = page.body.components(separatedBy: "\n").filter { !restater.skip($0) }.joined(separator: "\n"); return copy
    }

    /// Pages that match the message on a distinctive term, strongest passage first, each with
    /// the passage to send. Lines struck or restating an outdated note are never chosen.
    static func pages(_ pages: [LibraryPage], query: String, obsolete: [DailyPage.Obsolete]) -> [(page: LibraryPage, passage: String)] {
        let terms = terms(query, corpus: pages.map { $0.title + "\n" + $0.body }, commonShare: 0.2)
        guard !terms.distinctive.isEmpty else { return [] }
        func skip(_ line: String) -> Bool {
            DailyPage.isHeld(line) || obsolete.contains { DailyPage.restates(line, $0) }
        }
        var ranked: [(page: LibraryPage, passage: String, score: Double, total: Double)] = []
        for page in pages {
            let whole = match(terms, in: page.title + "\n" + page.body)
            guard whole.distinctive else { continue }
            if let found = passage(page.body, terms: terms, skip: skip) {
                ranked.append((page, found.text, found.score, whole.score))
            } else if match(terms, in: page.title).distinctive {
                // Matched by its title alone: its opening says what it is.
                let opening = MemoryCapsule.excerpt(page.body.components(separatedBy: "\n").filter { !skip($0) }.joined(separator: "\n"), limit: windowLimit)
                if !opening.isEmpty { ranked.append((page, opening, match(terms, in: page.title).score, whole.score)) }
            }
        }
        return strongest(ranked)
    }
    private static func strongest(_ found: [(page: LibraryPage, passage: String, score: Double, total: Double)]) -> [(page: LibraryPage, passage: String)] {
        var ranked = found
        ranked.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            if a.total != b.total { return a.total > b.total }
            return a.page.updatedAt > b.page.updatedAt
        }
        // A page matching far more weakly than the best one (one shared word, say) is noise, even
        // when the stronger pages are too long to fit: it never takes their place.
        let best = ranked.first?.score ?? 0
        return ranked.filter { $0.score >= best * pageRelativeCut }.map { ($0.page, $0.passage) }
    }
    /// round-end-freeze-fix: `pages(_:query:obsolete:)` read through RecallIndex: each page's words and
    /// lines as kept, the message and `restater`'s notes matched fresh. Same pages, passages and order.
    static func pages(_ pages: [LibraryPage], query: String, session: RecallSession, restater: RecallSession.Restater) -> [(page: LibraryPage, passage: String)] {
        let kept = pages.map(session.page)
        let terms = session.terms(query, corpus: kept.map(\.whole), commonShare: 0.2)
        guard !terms.terms.distinctive.isEmpty else { return [] }
        var ranked: [(page: LibraryPage, passage: String, score: Double, total: Double)] = []
        for (page, entry) in zip(pages, kept) {
            let whole = session.match(terms, in: entry.whole)
            guard whole.distinctive else { continue }
            if let found = passage(lines: entry.lines, terms: terms.terms, skipAt: { restater.skip(entry.lines[$0], entry.lineTexts[$0]) },
                                   foundAt: { Set(session.found(terms, in: entry.lineTexts[$0])) }) {
                ranked.append((page, found.text, found.score, whole.score))
            } else {
                let title = session.match(terms, in: session.text(page.title))
                guard title.distinctive else { continue }
                // Matched by its title alone: its opening says what it is.
                let opening = MemoryCapsule.excerpt(page.body.components(separatedBy: "\n").filter { !restater.skip($0) }.joined(separator: "\n"), limit: windowLimit)
                if !opening.isEmpty { ranked.append((page, opening, title.score, whole.score)) }
            }
        }
        return strongest(ranked)
    }
}
