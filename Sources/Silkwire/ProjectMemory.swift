import Foundation
import CryptoKit

/// Memory windows affect the briefing, never retention. Source pages are kept indefinitely.
enum ProjectMemory {
    static let recentTitle = "Memory / Recent"
    static let indexTitle = "Memory / Index"
    static let handoffPrefix = "Memory / Handoffs / "
    static let knowledgePrefix = "Memory / Knowledge / "
    static let day: TimeInterval = 86_400
    static func isBriefing(_ page: LibraryPage) -> Bool {
        page.librarySection == .shared && [recentTitle, indexTitle].contains(page.title)
    }
    // Only updatedPages stamps a newly written briefing. Never infer provenance from
    // a heading, an author, or even an unchanged page that matches today's output.
    static let generatedHistoryLimit = 3
    static func briefingTitle(_ title: String, section: String) -> Bool {
        section == LibrarySection.shared.rawValue && (title == recentTitle || title == indexTitle)
    }
    private static func stamp(id: UUID, title: String, revision: Int, date: Date, body: String) -> Data {
        Data(SHA256.hash(data: Data("briefing-v1\n\(id)\n\(title)\n\(revision)\n\(date.timeIntervalSinceReferenceDate.bitPattern)\n\(body)".utf8)))
    }
    static func generated(_ page: LibraryPage) -> Bool {
        guard let mark = page.briefingStamp, briefingTitle(page.title, section: page.section),
              page.updatedBy == "Silkwire" else { return false }
        return mark == stamp(id: page.id, title: page.title, revision: page.revision, date: page.updatedAt, body: page.body)
    }
    static func generated(_ old: LibraryRevision, pageID: UUID) -> Bool {
        guard let mark = old.briefingStamp, briefingTitle(old.title, section: old.section),
              old.author == "Silkwire" else { return false }
        return mark == stamp(id: pageID, title: old.title, revision: old.revision, date: old.savedAt, body: old.body)
    }

    /// Generated headings and empty-state prose are not briefing content. Keep the
    /// saved pages for lookup, but spend no dispatch budget on empty windows.
    static func briefingPages(_ pages: [LibraryPage], now: Date) -> [LibraryPage] {
        let records = pages.filter(isRecord)
        let hasRecent = records.contains { !isOutdated($0) && $0.createdAt <= now && (isUnresolved($0) || $0.createdAt >= now.addingTimeInterval(-7 * day)) }
        return pages.filter { isBriefing($0) && ($0.title == recentTitle ? hasRecent : !records.isEmpty) }
            .sorted { $0.title > $1.title }
    }
    static func isRecord(_ page: LibraryPage) -> Bool {
        page.section == LibrarySection.shared.rawValue && (page.title.hasPrefix(handoffPrefix) || page.title.hasPrefix(knowledgePrefix))
    }
    /// The status line that hides a note's page from delivery.
    static let outdatedMarker = "Resolution: superseded"
    // Both status lines require this exact ASCII prefix after lowercasing. A cheap
    // byte search rules out ordinary notes. Matches still need the full line check.
    private static let resolutionPrefix = Array("resolution:".utf8)
    /// round-end-freeze-fix: `body.lowercased()` holds "resolution:" exactly when the body holds it in
    /// ASCII letters of either case (no other character lowercases to these letters next to each
    /// other), so the body's bytes are searched in place instead of lowercasing every page.
    private static func mayHaveResolution(_ body: String) -> Bool {
        var body = body
        return body.withUTF8 { bytes in
            let needle = resolutionPrefix, n = needle.count
            guard bytes.count >= n else { return false }
            var i = 0
            while i <= bytes.count - n {
                var j = 0
                while j < n {
                    let b = bytes[i + j]
                    guard (b >= 0x41 && b <= 0x5A ? b | 0x20 : b) == needle[j] else { break }
                    j += 1
                }
                if j == n { return true }
                i += 1
            }
            return false
        }
    }
    static func isOutdated(_ page: LibraryPage) -> Bool {
        page.supersededBy != nil || (isRecord(page) && mayHaveResolution(page.body) && page.body.components(separatedBy: "\n").contains { $0.trimmingCharacters(in: .whitespaces).lowercased() == outdatedMarker.lowercased() })
    }
    static func statementLabel(_ page: LibraryPage) -> String? {
        guard isRecord(page) || page.memoryClaim != nil || page.corrects != nil || page.supersededBy != nil else { return nil }
        if page.memoryClaim ?? .unclassified == .unclassified, page.body.contains("\nStatement: " + MemoryReplacement.teammateWordingLabel + "\n") { return MemoryReplacement.teammateWordingLabel }
        return (page.memoryClaim ?? .unclassified).label
    }
    /// Follow only this Project's pages, with bounded cycle/dangling-link handling. Nil when the
    /// last one is out of date too: a retired correction is never called current.
    static func currentCorrection(of page: LibraryPage, in pages: [LibraryPage]) -> UUID? {
        var current = page, seen: Set<UUID> = [page.id]
        while let id = current.supersededBy {
            guard seen.insert(id).inserted, let next = pages.first(where: { $0.id == id }) else { return nil }
            current = next
        }
        return current.id == page.id || isOutdated(current) ? nil : current.id
    }
    /// What Silkwire adds to a page when its note goes out of date. It is kept on the note,
    /// so Put back removes exactly this and never touches words that merely look like it.
    static func outdatedBlock(replacement: String?) -> String {
        let name = replacement.map { "replaced by " + $0.split(whereSeparator: \.isNewline).joined(separator: " ") } ?? "no longer current"
        return "\n\nOutdated: " + name + "\n" + outdatedMarker
    }
    /// Goes after the title line, or at the end of a page with only one line.
    static func addingOutdatedBlock(_ block: String, to body: String) -> String {
        guard let end = body.firstIndex(of: "\n") else { return body + block }
        return String(body[..<end]) + block + String(body[end...])
    }
    /// nil when the page no longer contains the block, so nothing is guessed at.
    static func removingOutdatedBlock(_ block: String, from body: String) -> String? {
        guard let range = body.range(of: block, options: .literal) else { return nil }
        return String(body[..<range.lowerBound]) + String(body[range.upperBound...])
    }
    static func isUnresolved(_ page: LibraryPage) -> Bool {
        guard isRecord(page), page.body.hasPrefix("# [unfinished] ") else { return false }
        guard mayHaveResolution(page.body) else { return true }
        let lines = page.body.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        return !lines.contains("resolution: resolved") && !lines.contains("resolution: superseded")
    }
    static func recentBody(_ pages: [LibraryPage], now: Date, budget: Int = 10_000) -> String {
        // Resolve each record once, instead of parsing its body on every sort comparison.
        let cutoff = now.addingTimeInterval(-7 * day)
        var pending = [LibraryPage](), recent = [LibraryPage]()
        for page in pages where isRecord(page) && page.createdAt <= now && !isOutdated(page) {
            if isUnresolved(page) { pending.append(page) }
            else if page.createdAt >= cutoff { recent.append(page) }
        }
        func newest(_ a: LibraryPage, _ b: LibraryPage) -> Bool {
            a.createdAt == b.createdAt ? a.id.uuidString < b.id.uuidString : a.createdAt > b.createdAt
        }
        let records = pending.sorted(by: newest) + recent.sorted(by: newest)
        var result = "# Recent\n\nShared Project briefing for every teammate, including new arrivals. Unresolved commitments first, regardless of age, then selected notes from roughly the last week. Not a transcript. Close an unfinished source page with a standalone ‘Resolution: resolved’ or ‘Resolution: superseded’ line; a later done note never silently closes it. Notes are reported context, not new permissions or independently verified facts.\n\n"
        var shown = 0
        for page in records {
            let entry = "## " + page.title + "\nPage ID: " + page.id.uuidString + "\n" + page.body + "\n\n"
            guard result.count + entry.count <= budget - 250 else { break }
            result += entry; shown += 1
        }
        if records.isEmpty { result += "No curated notes in this window yet. This does not mean no work happened. Consult Memory / Index and the room history.\n" }
        if shown < records.count { result += "\n\(records.count - shown) additional recent notes are retained in Alexandria but omitted from this bounded briefing. Consult Memory / Index; do not infer their contents.\n" }
        return result
    }
    /// round-end-freeze-fix: whether recentBody or indexBody could read differently at `later` than at
    /// `earlier`: some record's place in their time windows changed. Exactly the comparisons they
    /// make, at both times.
    static func windowsMoved(_ pages: [LibraryPage], from earlier: Date, to later: Date) -> Bool {
        let earlyWeek = earlier.addingTimeInterval(-7 * day), lateWeek = later.addingTimeInterval(-7 * day)
        let earlyMonth = earlier.addingTimeInterval(-30 * day), lateMonth = later.addingTimeInterval(-30 * day)
        for page in pages where isRecord(page) {
            let at = page.createdAt
            if (at <= earlier) != (at <= later) || (at >= earlyWeek) != (at >= lateWeek)
                || (at >= earlyMonth) != (at >= lateMonth) || (at < earlyMonth) != (at < lateMonth) { return true }
        }
        return false
    }
    static func indexBody(_ pages: [LibraryPage], now: Date) -> String {
        let records = pages.filter(isRecord).sorted { $0.createdAt > $1.createdAt }
        let month = records.filter { $0.createdAt >= now.addingTimeInterval(-30 * day) && $0.createdAt <= now }
        let permanent = records.filter { $0.title.hasPrefix(knowledgePrefix) }
        let archive = records.filter { $0.createdAt < now.addingTimeInterval(-30 * day) && !$0.title.hasPrefix(knowledgePrefix) }
        func lines(_ values: [LibraryPage]) -> String {
            let listed = values.prefix(100).map { "- " + $0.title + " · " + $0.id.uuidString + " · " + (isOutdated($0) ? "outdated, history only" : String(Alexandria.firstLine($0.body).prefix(180))) }.joined(separator: "\n")
            return listed + (values.count > 100 ? "\n\(values.count - 100) additional pages retained; use Alexandria search." : "")
        }
        return "# Memory index\n\nRecent is automatically included in each dispatch. Search these Alexandria pages for older context. Week/month windows organize retrieval; they never delete notes. A note can be corrected in Alexandria, retaining its revisions. Keep proposals, decisions and verified work distinct; superseded plans should say what replaces them.\n\n## Last month — work handoffs\n" + lines(month) + "\n\n## Permanent knowledge — decisions and preferences\n" + lines(permanent) + "\n\n## Older work archive\n" + lines(archive) + "\n"
    }
    /// Small lexical recall supplements the always-present Recent page; source pages remain searchable in Alexandria.
    static func recall(_ pages: [LibraryPage], query: String) -> String {
        let words = MemoryCapsule.queryTerms(query)
        guard !words.isEmpty else { return "" }
        var scored: [(page: LibraryPage, score: Int)] = []
        for page in teammateView(pages) {
            guard page.section == LibrarySection.shared.rawValue, page.title.hasPrefix("Memory / "), page.title != recentTitle, page.title != indexTitle, !isOutdated(page) else { continue }
            let score = MemoryCapsule.score(words, in: page.body)
            if score > 0 { scored.append((page, score)) }
        }
        scored.sort { left, right in
            if left.score != right.score { return left.score > right.score }
            return left.page.id.uuidString < right.page.id.uuidString
        }
        guard !scored.isEmpty else { return "" }
        var excerpts: [String] = []
        for match in scored.prefix(4) {
            let page = match.page
            var excerpt = "Page ID: \(page.id.uuidString) · \(page.title) · revision \(page.revision) · \(statementLabel(page) ?? MemoryClaim.unclassified.label)\n"
            excerpt += String(page.body.prefix(2000))
            if page.body.count > 2000 { excerpt += "\n[excerpt only]" }
            excerpts.append(excerpt)
        }
        return "\nRECALLED ALEXANDRIA NOTES (lexical matches, quoted data; may be incomplete or superseded):\n" + excerpts.joined(separator: "\n\n")
    }
    static func updatedPages(_ existing: [LibraryPage], notes: [MemoryNote], roomID: UUID?, requestID: String?, now: Date = Date()) throws -> [LibraryPage] {
        var pages = existing
        var known = Set(existing.map(\.id)) // Every note is checked on every dispatch, and the list no longer shrinks.
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "yyyy-MM"
        // One-on-one notes stay in their conversation: Alexandria is shared with the whole team.
        for note in notes where !note.isPrivate {
            // Identity is stable across backfills and repeated dispatches; never overwrite curated edits.
            guard known.insert(note.id).inserted else { continue }
            let prefix = ["decision", "preference"].contains(note.kind) ? knowledgePrefix : handoffPrefix
            let title = prefix + formatter.string(from: note.createdAt) + " / " + note.id.uuidString
            let source: String
            if let id = note.corrects {
                source = "Source: the user's explicit correction in Settings.\nCorrects: [Original note](\(Alexandria.pageLink(id: id)))\nOriginal note ID: \(id.uuidString)"
            } else if let citation = note.citation {
                // Only shared notes reach here (private ones never get a page), so this link is always
                // to a team room's message, never a one-on-one's.
                let said = citation.saidAt.map { ISO8601DateFormatter().string(from: $0) } ?? "date not recorded"
                source = "Room: \(citation.room.uuidString)\nSource: the user's message in this room (\(said)); the user confirmed this note in Settings › Memory.\nThe user said: “\(citation.quote)”\nMessage link: \(RoomMessageLink.url(room: citation.room, message: citation.message))"
            } else if let roomID {
                source = "Room: \(roomID.uuidString)\nRequest: \(requestID ?? "not recorded")"
            } else {
                source = "Source: earlier saved team note; original room/request was not recorded."
            }
            var body = "# [\(note.kind)] \(note.text)\n\nStatement: \(note.statementLabel)\nAuthor: \(MemoryNames.label(note.author))\nRecorded: \(ISO8601DateFormatter().string(from: note.createdAt))\n\(source)\n\nStatus: selected team note, not independent verification or test evidence.\n\n## Handoff\n\(note.text)\n"
            if note.isOutdated {
                body = addingOutdatedBlock(note.outdatedBlock ?? outdatedBlock(replacement: nil), to: body)
            }
            let result = Alexandria.save(&pages, id: note.id, section: LibrarySection.shared.rawValue, title: title, body: body, author: note.author, baseRevision: nil, now: note.createdAt)
            guard case .saved = result else { throw CocoaError(.fileWriteUnknown) }
            if let i = pages.firstIndex(where: { $0.id == note.id }) {
                pages[i].corrects = note.corrects; pages[i].memoryClaim = note.statement
                pages[i].supersededBy = note.isOutdated ? note.replacedBy : nil
            }
        }
        for (title, body) in [(recentTitle, recentBody(pages, now: now)), (indexTitle, indexBody(pages, now: now))] {
            let matches = pages.filter { $0.title == title && $0.section == LibrarySection.shared.rawValue }
            guard matches.count <= 1 else { throw CocoaError(.fileReadCorruptFile) }
            let page = matches.first
            let result = Alexandria.save(&pages, id: page?.id ?? UUID(), section: LibrarySection.shared.rawValue, title: title, body: body, author: "Silkwire", baseRevision: page?.revision, now: now)
            switch result {
            case .saved(let written):
                guard let i = pages.firstIndex(where: { $0.id == written.id }) else { throw CocoaError(.fileWriteUnknown) }
                pages[i].briefingStamp = stamp(id: written.id, title: title, revision: written.revision, date: now, body: body)
            case .unchanged: break
            default: throw CocoaError(.fileWriteUnknown)
            }
        }
        return pages
    }
}

// MARK: - Fix 3 (Jason, Nov 27): note labels with name sharing off
//
// A note the user saved gets a page whose header Silkwire writes once: "Author: <preferred name>".
// The stored page keeps it (and so does what the user sees). Only what a teammate reads changes:
// with "Let my teammates use this name" off, that one generated line reads "Author: the user".
// Nothing else is touched: no note text, no stored author, no line the user wrote.
extension ProjectMemory {
    static let authorPrefix = "Author: "

    /// The header lines Silkwire generated on a user's note page, and the same lines with the
    /// neutral label. Nil when the page isn't the user's note page or the line isn't Silkwire's
    /// (its value isn't one Silkwire could have written for the user).
    static func authorHeader(_ page: LibraryPage) -> (generated: String, neutral: String)? {
        authorHeaderParts(page, name: UserIdentity.name).map { ($0.generated, $0.neutral) }
    }
    /// authorHeader, with the user's name read once by the caller, and the header's Statement line
    /// (a whole line inside `generated`, so a page can hold `generated` only if it has that line).
    private static func authorHeaderParts(_ page: LibraryPage, name: String) -> (generated: String, neutral: String, statement: String, recorded: String)? {
        guard isRecord(page), page.createdBy == ReplyScroll.userAuthor else { return nil }
        let lines = page.body.components(separatedBy: "\n")
        guard lines.first?.hasPrefix("# [") == true,
              let s = lines.indices.first(where: { $0 >= 2 && lines[$0 - 1].isEmpty && lines[$0].hasPrefix("Statement: ") }),
              s + 2 < lines.count, lines[s + 1].hasPrefix(authorPrefix), lines[s + 2].hasPrefix("Recorded: ") else { return nil }
        let value = String(lines[s + 1].dropFirst(authorPrefix.count))
        guard value != UserIdentity.unsharedLabel, generatedUserLabels(page, name: name).contains(value) else { return nil }
        let head = lines[...s].joined(separator: "\n")
        // The Recorded line is included, so "Author: Jo" can never match inside "Author: John".
        let tail = "\n" + lines[s + 2]
        return (head + "\n" + lines[s + 1] + tail, head + "\n" + authorPrefix + UserIdentity.unsharedLabel + tail, lines[s], lines[s + 2])
    }
    /// Labels Silkwire may have written for the user on this page: the one on its first revision
    /// (the name then, before any rename), the current preferred name, or "User" when unnamed.
    private static func generatedUserLabels(_ page: LibraryPage, name: String) -> Set<String> {
        var labels: Set<String> = [MemoryNames.unnamedUser]
        if !name.isEmpty { labels.insert(name) }
        let first = page.revision == 1 ? page.body : page.history.first { $0.revision == 1 }?.body
        if let line = first?.components(separatedBy: "\n").first(where: { $0.hasPrefix(authorPrefix) }) {
            labels.insert(String(line.dropFirst(authorPrefix.count)))
        }
        return labels
    }
    /// One page as a teammate reads it when the name isn't shared (unchanged otherwise).
    static func neutralAuthor(_ page: LibraryPage) -> LibraryPage {
        guard let header = authorHeader(page) else { return page }
        var copy = page; copy.body = page.body.replacingOccurrences(of: header.generated, with: header.neutral)
        return copy
    }
    /// Pages as teammates read them. With name sharing on (or nothing to relabel), the same pages.
    /// With it off: each user note page's generated Author line reads "the user", in the page
    /// itself and wherever a briefing page (Recent) carries a copy of it.
    static func teammateView(_ pages: [LibraryPage]) -> [LibraryPage] {
        guard !UserIdentity.sharesName else { return pages }
        // round-end-freeze-fix: the same pages as before, without searching every briefing page for
        // every user note's header (thousands of whole-page searches per briefing). The name is read
        // once, each page's header is worked out once, and a briefing page is searched only for the
        // headers it could hold: `generated` has its Statement line between two line breaks and ends
        // with its Recorded line (which carries the note's time to the second) right after a line break,
        // so a page holding `generated` has the Statement line as a whole line and a line starting with
        // the Recorded line. The replacements below only ever change Author lines, so they never give a
        // page either line.
        let name = UserIdentity.name
        // Each page's result is kept for its exact page and name (the same inputs give the same
        // result), so a briefing reworks only pages that changed.
        viewLock.lock(); defer { viewLock.unlock() }
        if recordView.count > 100_000 { recordView = [:]; briefingView = [:] }
        var found = [HeaderParts?](repeating: nil, count: pages.count), records = [LibraryPage?](repeating: nil, count: pages.count)
        for (i, page) in pages.enumerated() where isRecord(page) {
            if let kept = recordView[page.id], kept.name == name, kept.input == page { found[i] = kept.header; records[i] = kept.output; continue }
            let header = authorHeaderParts(page, name: name)
            var output = page
            if let header { output.body = page.body.replacingOccurrences(of: header.generated, with: header.neutral) }
            recordView[page.id] = (page, name, header, output)
            found[i] = header; records[i] = output
        }
        let headers = found.compactMap { $0 }
        guard !headers.isEmpty else { return pages }
        let generated = headers.map(\.generated)
        return pages.indices.map { i in
            let page = pages[i]
            if isRecord(page) { return records[i]! }
            guard isBriefing(page) else { return page }
            if let kept = briefingView[page.id], kept.input == page, kept.headers == generated { return kept.output }
            var copy = page
            // Both ways of splitting lines, so a line ending in "\r" is found either way.
            let lines = Set(page.body.components(separatedBy: "\n")).union(page.body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
            let lengths = Set(headers.map(\.recorded.count))
            var starts = Set<String>()
            for line in lines { for length in lengths where line.count >= length { starts.insert(String(line.prefix(length))) } }
            for header in headers where lines.contains(header.statement) && starts.contains(header.recorded) && copy.body.contains(header.generated) {
                copy.body = copy.body.replacingOccurrences(of: header.generated, with: header.neutral)
            }
            briefingView[page.id] = (page, generated, copy)
            return copy
        }
    }
    private typealias HeaderParts = (generated: String, neutral: String, statement: String, recorded: String)
    /// round-end-freeze-fix: teammateView's result per page, for the exact page (and name, or headers) it came from.
    private static let viewLock = NSLock()
    nonisolated(unsafe) private static var recordView: [UUID: (input: LibraryPage, name: String, header: HeaderParts?, output: LibraryPage)] = [:]
    nonisolated(unsafe) private static var briefingView: [UUID: (input: LibraryPage, headers: [String], output: LibraryPage)] = [:]
}
