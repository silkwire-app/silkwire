import Foundation

// What Alexandria SHOWS, never where pages are stored (Alexandria cleanup, Nov 23).
// Saved team-memory notes stay Shared pages with their stored titles, addresses, links
// and History; this only decides which shelf lists them, the title a reader sees, and
// which lines of a page are tucked into Details. Nothing here writes a page.
extension Alexandria {
    /// Every page Silkwire keeps for team memory: saved notes plus the generated
    /// Recent and Index briefings ("Memory / …" titles on the Shared shelf).
    static func isTeamMemory(_ page: LibraryPage) -> Bool {
        page.section == LibrarySection.shared.rawValue && page.title.hasPrefix("Memory / ")
    }
    static let teamMemoryShelf = "Team memory"
    static let teamMemoryBlurb = "Notes teammates saved to team memory, newest first. They stay out of Recently edited and the other shelves; search still finds them."

    /// The shelf a page is listed on, as a reader sees it.
    static func shelfTitle(_ page: LibraryPage) -> String {
        isTeamMemory(page) ? teamMemoryShelf : page.librarySection.fullTitle
    }
    /// A shelf's pages without the team-memory notes (they have their own shelf).
    static func shelfPages(_ pages: [LibraryPage], in section: LibrarySection) -> [LibraryPage] {
        self.pages(pages, in: section).filter { !isTeamMemory($0) }
    }
    /// Recently edited and the front page: never a team-memory note.
    static func recentlyEdited(_ pages: [LibraryPage], limit: Int) -> [LibraryPage] {
        Array(pages.filter { !isTeamMemory($0) }.sorted { $0.updatedAt > $1.updatedAt }.prefix(limit))
    }
    /// The Team memory shelf: the two briefings first, then every note, newest first.
    static func teamMemoryPages(_ pages: [LibraryPage]) -> [LibraryPage] {
        let memory = pages.filter(isTeamMemory)
        let briefings = memory.filter(ProjectMemory.isBriefing).sorted { $0.title > $1.title }
        let notes = memory.filter { !ProjectMemory.isBriefing($0) }.sorted { $0.createdAt == $1.createdAt ? $0.id.uuidString < $1.id.uuidString : $0.createdAt > $1.createdAt }
        return briefings + notes
    }
    /// Notes grouped by the month they were saved ("November 2026"), newest month first.
    static func teamMemoryMonths(_ pages: [LibraryPage]) -> [(month: String, pages: [LibraryPage])] {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "LLLL yyyy"
        var order: [String] = [], groups: [String: [LibraryPage]] = [:]
        for page in teamMemoryPages(pages) {
            let key = ProjectMemory.isBriefing(page) ? "Briefings" : formatter.string(from: page.createdAt)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(page)
        }
        return order.map { ($0, groups[$0] ?? []) }
    }

    // MARK: Titles

    /// The note's kind from its first line ("# [decision] …"), for display.
    static func memoryKind(_ page: LibraryPage) -> String? {
        guard ProjectMemory.isRecord(page), let line = page.body.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init),
              let open = line.range(of: "["), let close = line.range(of: "]"), open.upperBound <= close.lowerBound else { return nil }
        let kind = line[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
        return kind.isEmpty ? nil : kind.prefix(1).uppercased() + kind.dropFirst()
    }
    /// What a saved note says, without its kind tag: the "## Handoff" text, or its first line.
    static func memoryText(_ page: LibraryPage) -> String {
        let lines = page.body.components(separatedBy: "\n")
        if let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "## Handoff" }) {
            let text = lines[(start + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        var first = lines.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }?.trimmingCharacters(in: .whitespaces) ?? ""
        if first.hasPrefix("# ") { first.removeFirst(2) }
        if first.hasPrefix("["), let close = first.firstIndex(of: "]") { first = String(first[first.index(after: close)...]).trimmingCharacters(in: .whitespaces) }
        return first
    }
    /// The title a reader sees. Saved notes show their first few words, never an ID;
    /// every other page keeps the title it was saved with.
    static func displayTitle(_ page: LibraryPage) -> String {
        guard isTeamMemory(page) else { return page.title }
        if page.title == ProjectMemory.recentTitle { return "Recent briefing" }
        if page.title == ProjectMemory.indexTitle { return "Memory index" }
        guard ProjectMemory.isRecord(page) else { return String(page.title.dropFirst("Memory / ".count)) }
        let words = firstWords(memoryText(page))
        return words.isEmpty ? (memoryKind(page) ?? "Saved note") : words
    }
    /// The first few words of a note: a short date lead-in ("Nov 23:") is dropped because
    /// the date is shown beside it; ends at a word boundary with an ellipsis when cut.
    static func firstWords(_ text: String, words limit: Int = 9, characters: Int = 64) -> String {
        var flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        if let lead = flat.range(of: #"^[A-Z][a-z]{2} \d{1,2}(, \d{4})?:\s+"#, options: .regularExpression) { flat.removeSubrange(lead) }
        flat = flat.replacingOccurrences(of: #"[*_`]+"#, with: "", options: .regularExpression)
        let all = flat.split(separator: " ", omittingEmptySubsequences: true)
        var out = ""
        for word in all.prefix(limit) {
            let next = out.isEmpty ? String(word) : out + " " + word
            if next.count > characters { break }
            out = next
        }
        if out.isEmpty, let word = all.first { out = String(word.prefix(characters)) }
        let cut = out.count < flat.count
        // Never end on an open bracket: "ideas (Lost…" reads better as "ideas…".
        if cut, let open = out.lastIndex(of: "("), !out[open...].contains(")"), out.distance(from: out.startIndex, to: open) > 12 {
            out = String(out[..<open]).trimmingCharacters(in: .whitespaces)
        }
        while cut, let last = out.last, ",;:–-".contains(last) { out.removeLast() }
        return cut ? out + "…" : out
    }

    /// Finds a page from a saved link: by ID, or by the title it was stored with (so links
    /// written before readable titles still open the same note).
    static func linkedPage(_ url: URL, in pages: [LibraryPage]) -> LibraryPage? {
        if let id = linkedPageID(url) { return pages.first { $0.id == id } }
        guard let title = linkedTitle(url) else { return nil }
        return pages.first { $0.title == title } ?? page(titled: title, in: pages)
    }
}

/// Reading view of a page: the text to draw and the lines tucked into Details.
/// Presentation only: the stored Markdown is never changed.
struct AlexandriaPresentation: Equatable {
    var body: String
    var details: [DocumentDetails.Field]

    /// Lines Silkwire writes that carry an internal ID (page, room, request).
    static let idKeys = ["Page ID", "Room", "Request", "Original note ID"]
    static let noteKeys = ["Statement", "Author", "Recorded", "Source", "Status"]
    static func isIDValue(_ value: String) -> Bool {
        value.range(of: #"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$"#, options: .regularExpression) != nil
            || value == "not recorded"
    }
    /// "Key: value" when it is one of Silkwire's ID lines.
    static func idLine(_ line: String) -> DocumentDetails.Field? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        for key in idKeys where trimmed.hasPrefix(key + ": ") {
            let value = String(trimmed.dropFirst(key.count + 2)).trimmingCharacters(in: .whitespaces)
            if isIDValue(value) { return .init(key: key, value: value) }
        }
        return nil
    }

    static func make(_ page: LibraryPage, pages: [LibraryPage]) -> AlexandriaPresentation {
        if ProjectMemory.isRecord(page) { return note(page) }
        if ProjectMemory.isBriefing(page) { return briefing(page, pages: pages) }
        var details: [DocumentDetails.Field] = []
        let kept = AlexandriaReading.displayBody(page.body, title: page.title).components(separatedBy: "\n").filter { line in
            guard let field = idLine(line) else { return true }
            details.append(field); return false
        }
        return .init(body: kept.joined(separator: "\n"), details: details)
    }

    /// A saved note reads as its text; who saved it, when, and the room/request IDs go to Details.
    static func note(_ page: LibraryPage) -> AlexandriaPresentation {
        var lines = page.body.components(separatedBy: "\n")
        if let first = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }), lines[first].hasPrefix("# ") { lines.remove(at: first) }
        var details: [DocumentDetails.Field] = [], kept: [String] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "## Handoff" { continue }
            if let field = idLine(trimmed) { details.append(field); continue }
            if let key = noteKeys.first(where: { trimmed.hasPrefix($0 + ": ") }) {
                details.append(.init(key: key, value: String(trimmed.dropFirst(key.count + 2)))); continue
            }
            kept.append(line)
        }
        details.append(.init(key: "Page ID", value: page.id.uuidString))
        let body = kept.joined(separator: "\n").replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return .init(body: body.trimmingCharacters(in: .whitespacesAndNewlines), details: details)
    }

    /// The Recent and Index briefings, as readable link lists: each note by its readable
    /// title (a link to it), never by "Memory / Handoffs / … / <ID>".
    static func briefing(_ page: LibraryPage, pages: [LibraryPage]) -> AlexandriaPresentation {
        let byID = Dictionary(pages.map { ($0.id.uuidString.uppercased(), $0) }, uniquingKeysWith: { a, _ in a })
        func noteID(_ text: String) -> String? {
            guard let range = text.range(of: #"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#, options: .regularExpression) else { return nil }
            return String(text[range]).uppercased()
        }
        func link(_ id: String) -> String {
            guard let note = byID[id] else { return "A saved note" }
            let kind = Alexandria.memoryKind(note).map { " · " + $0 } ?? ""
            return "[" + Alexandria.displayTitle(note).replacingOccurrences(of: "]", with: ")").replacingOccurrences(of: "[", with: "(") + "](" + Alexandria.pageLink(id: note.id) + ")" + kind
        }
        var out: [String] = [], skipping = false
        let lines = AlexandriaReading.displayBody(page.body, title: page.title).components(separatedBy: "\n")
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // Recent: "## Memory / … / <ID>" starts a note; its copied body is replaced by a link.
            if trimmed.hasPrefix("## Memory / "), let id = noteID(trimmed) {
                out.append("- " + link(id)); skipping = true; continue
            }
            // Index: "- Memory / … / <ID> · <ID> · first line".
            if trimmed.hasPrefix("- Memory / "), let id = noteID(trimmed) { out.append("- " + link(id)); continue }
            // A note's copied body ends at the next note or at the briefing's closing line.
            if skipping, trimmed.contains("additional recent notes are retained") || trimmed.hasPrefix("No curated notes") { skipping = false }
            if skipping { continue }
            if idLine(trimmed) != nil { continue }
            out.append(line)
        }
        return .init(body: out.joined(separator: "\n"), details: [.init(key: "Page ID", value: page.id.uuidString)])
    }
}

/// One heading on the page, for the reader's "On this page" rail.
struct AlexandriaHeading: Equatable, Identifiable {
    /// The Markdown block index; the reader tags that block "md-<id>".
    let id: Int
    let level: Int
    let text: String
    let number: String
    let checked: Bool?
    static func anchor(_ id: Int) -> String { "md-\(id)" }
}

extension AlexandriaReading {
    /// The page's own headings, in order, from the same blocks the reader draws.
    static func outline(_ source: String) -> [AlexandriaHeading] {
        MessageMarkdown.documentBlocks(source).filter { $0.kind == "heading" && $0.level <= 3 }.map { block in
            let item = MarkdownBlock.headingParts(block.text)
            return AlexandriaHeading(id: block.id, level: block.level, text: item.text, number: item.number, checked: item.checked)
        }
    }
}
