import Foundation
import CryptoKit

// round-end-freeze-fix: the briefing read through RecallIndex chooses exactly what the old code chose.
// Synthetic data only (a seeded generator); nothing reads a real library.
//
// 1. The matching rules, fuzzed with awkward Unicode: every term found (or not) exactly as
//    Recall.matches finds it, and every "restates a corrected or forgotten note" answer exactly as
//    DailyPage.restates gives it.
// 2. Recall.pages, the decisions section and today's page, old against new, on many queries.
// 3. Whole briefings: the old prepare (copied below, unchanged, using the old functions) against the new
//    one, for a team room and a one-on-one, text, manifest and omissions identical.
// 4. Forgotten and corrected notes never travel; a one-on-one's private notes never reach a shared room.
// 5. Timing: one briefing on 5,000 notes + 200 pages, kept index, under 100 ms.

struct BenchRandom {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(_ range: Range<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
    mutating func chance(_ p: Double) -> Bool { Double(next() % 1_000_000) / 1_000_000 < p }
    mutating func uuid() -> UUID {
        let a = next(), b = next()
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { bytes[i] = UInt8(truncatingIfNeeded: a >> (8 * UInt64(i))); bytes[8 + i] = UInt8(truncatingIfNeeded: b >> (8 * UInt64(i))) }
        bytes[6] = (bytes[6] & 0x0F) | 0x40; bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

/// The synthetic Project. `notes` + `pages` other pages; the rest of the library is what
/// ProjectMemory.updatedPages writes for the shared notes (one record page each, plus Recent and Index).
struct BenchFixture {
    static let now = Date(timeIntervalSince1970: 1_797_768_000) // 2026-12-20 12:00 UTC
    var project: Project
    var teamRoom: UUID
    var oneOnOne: UUID
    var otherOneOnOne: UUID
    var vocabulary: [String]
    var queries: [String]

    /// `obsoleteScale`: how many corrections (250), replaced (150) and retired (100) notes, as a share.
    static func make(notes noteCount: Int = 5_000, pages pageCount: Int = 200, obsoleteScale: Double = 1, seed: UInt64 = 0x5EED_2026_1220) throws -> BenchFixture {
        var rng = BenchRandom(state: seed)
        let syllables = ["ka", "lo", "mi", "ter", "on", "sil", "wire", "ra", "ven", "dor", "pa", "ex", "qu", "is", "an", "tor", "el", "ix", "um", "bra", "zen", "fo", "lu", "gri", "sto", "nel", "vak", "ri", "ost", "ume"]
        var vocabulary: [String] = []
        var seen = Set<String>()
        while vocabulary.count < 4_000 {
            let word = (0..<rng.int(2..<5)).map { _ in syllables[rng.int(0..<syllables.count)] }.joined()
            if seen.insert(word).inserted { vocabulary.append(word) }
        }
        // Ordinary words (stop words and conversational ones included), short acronyms and a few
        // non-ASCII words, mixed in at realistic ranks.
        let ordinary = ["the", "and", "for", "with", "this", "that", "team", "note", "work", "build", "room", "turn", "reply", "window", "freeze", "chime", "memory", "page", "teammate",
                        "decision", "keep", "send", "stop", "next", "update", "release", "staging", "install", "sidebar", "pill", "avatar", "spider", "logo", "theme", "dark", "light",
                        "test", "suite", "check", "receipt", "bundle", "handoff", "review", "fix", "bug", "crash", "slow", "fast", "main", "thread", "queue", "index", "search", "words",
                        "api", "dns", "ios", "ui", "db", "ci", "mac", "app", "sdk", "url", "pdf", "gpu", "cpu", "ram", "ssd", "vps",
                        "café", "naïve", "résumé", "Zürich", "日本語", "señal", "façade", "coöperate"]
        for (i, word) in ordinary.enumerated() { vocabulary.insert(word, at: min(vocabulary.count, i * 7 + rng.int(0..<5))) }
        func word() -> String {
            // Zipf-like: rank r with weight about 1/r.
            let u = Double(rng.next() % 1_000_000) / 1_000_000
            let rank = Int(pow(Double(vocabulary.count), u)) - 1
            return vocabulary[max(0, min(vocabulary.count - 1, rank))]
        }
        func sentence(_ range: Range<Int>) -> String {
            var words = (0..<rng.int(range)).map { _ in word() }
            words[0] = words[0].prefix(1).uppercased() + words[0].dropFirst()
            if rng.chance(0.15) { words.insert(rng.chance(0.5) ? "·" : "—", at: rng.int(1..<max(2, words.count))) }
            if rng.chance(0.1) { let i = rng.int(0..<words.count); words[i] = "“" + words[i] + "”" }
            if rng.chance(0.1) { let i = rng.int(0..<words.count); words[i] = words[i].uppercased() }
            if rng.chance(0.15) { let i = rng.int(0..<words.count); words[i] += "," }
            return words.joined(separator: " ") + (rng.chance(0.2) ? "?" : ".")
        }

        let teamRoom = rng.uuid(), oneOnOne = rng.uuid(), otherOneOnOne = rng.uuid()
        let authors = ["Claude", "Codex", "Eve", "Grok", ReplyScroll.userAuthor]
        let kinds = ["handoff", "handoff", "handoff", "handoff", "decision", "decision", "decision", "preference", "proposal", "estimate"]
        var notes: [MemoryNote] = []
        for i in 0..<noteCount {
            var note = MemoryNote(kind: kinds[rng.int(0..<kinds.count)], text: sentence(8..<30), author: authors[rng.int(0..<authors.count)])
            note.id = rng.uuid()
            note.createdAt = now.addingTimeInterval(-Double(noteCount - i) * 1_800 - Double(rng.int(0..<1_200)))
            if rng.chance(0.06) { note.privateRoom = oneOnOne } else if rng.chance(0.02) { note.privateRoom = otherOneOnOne }
            notes.append(note)
        }
        // Corrections, notes replaced by a newer one, and notes simply marked outdated: about 500 obsolete.
        var corrected = 0, replaced = 0, retired = 0
        for i in stride(from: 3, to: notes.count - 50, by: 1) where !notes[i].isOutdated && notes[i].corrects == nil {
            if Double(corrected) < 250 * obsoleteScale, rng.chance(0.08) {
                var words = notes[i].text.split(separator: " ").map(String.init)
                for _ in 0..<rng.int(1..<4) { words[rng.int(0..<words.count)] = word() }
                var correction = MemoryNote(kind: notes[i].kind, text: words.joined(separator: " "), author: ReplyScroll.userAuthor)
                correction.id = rng.uuid(); correction.createdAt = notes[i].createdAt.addingTimeInterval(600)
                correction.corrects = notes[i].id; correction.claim = .jasonDecision; correction.privateRoom = notes[i].privateRoom
                notes[i].outdatedAt = correction.createdAt
                notes.append(correction); corrected += 1
            } else if Double(replaced) < 150 * obsoleteScale, rng.chance(0.05) {
                let newer = notes[rng.int((i + 1)..<notes.count)]
                guard newer.visible(in: notes[i].privateRoom), !newer.isOutdated else { continue }
                notes[i].outdatedAt = now.addingTimeInterval(-86_400); notes[i].replacedBy = newer.id; replaced += 1
            } else if Double(retired) < 100 * obsoleteScale, rng.chance(0.03) {
                notes[i].outdatedAt = now.addingTimeInterval(-43_200); retired += 1
            }
        }
        notes.sort { $0.createdAt < $1.createdAt }

        var library = try ProjectMemory.updatedPages([], notes: notes, roomID: teamRoom, requestID: nil, now: now)
        func page(_ title: String, _ body: String, updated: Date) -> LibraryPage {
            LibraryPage(id: rng.uuid(), section: LibrarySection.shared.rawValue, title: title, body: body, createdBy: authors[rng.int(0..<4)], createdAt: updated.addingTimeInterval(-86_400),
                        updatedBy: authors[rng.int(0..<4)], updatedAt: updated, revision: rng.int(1..<9), history: [])
        }
        func body(_ title: String, sections: Range<Int>) -> String {
            var out = "# " + title + "\n\n" + sentence(10..<20) + "\n"
            for _ in 0..<rng.int(sections) {
                out += "\n## " + sentence(2..<5).dropLast() + "\n"
                for _ in 0..<rng.int(2..<9) { out += (rng.chance(0.6) ? "- " : "") + sentence(6..<26) + "\n" }
            }
            return out
        }
        var extra: [LibraryPage] = []
        extra.append(page("North Star", body("North Star", sections: 2..<4), updated: now.addingTimeInterval(-7 * 86_400)))
        let decisions = page("Settled decisions", body("Settled decisions", sections: 5..<9), updated: now.addingTimeInterval(-2 * 86_400))
        extra.append(decisions)
        extra.append(page(AlexandriaAgentWrite.futureTitle, body("Future", sections: 1..<3), updated: now.addingTimeInterval(-3 * 86_400)))
        // Today's team page: some lines restate obsolete notes, so the struck-line rules are exercised.
        let obsolete = notes.filter { $0.isOutdated && !$0.isPrivate }
        var today = DailyPage.newBody(now)
        for i in 0..<8 { today += "- " + (i % 3 == 0 ? obsolete[(i * 7) % obsolete.count].text : sentence(6..<14)) + " — " + authors[i % 4] + "\n" }
        extra.append(page(DailyPage.title(now), today, updated: now.addingTimeInterval(-3_600)))
        while extra.count < pageCount {
            let title = sentence(2..<5).dropLast().description
            var page = page(title, body(title, sections: 2..<8), updated: now.addingTimeInterval(-Double(rng.int(3_600..<(90 * 86_400)))))
            // A few pages repeat an obsolete note's words in one line.
            if rng.chance(0.25) { page.body += "\n- " + obsolete[rng.int(0..<obsolete.count)].text + "\n" }
            extra.append(page)
        }
        library += extra
        var project = Project()
        project.id = rng.uuid()
        project.name = "Synthetic recall bench"
        project.memory = notes
        project.library = library
        project.decisionsPageID = decisions.id

        // Fixed queries: rare words, common words, short acronyms, a non-ASCII word, an exact obsolete
        // note, a correction's new wording, a private note's words, stop words only.
        let shared = notes.filter { !$0.isPrivate && !$0.isOutdated }
        let privateNote = notes.first { $0.privateRoom == oneOnOne && !$0.isOutdated }!
        let correction = notes.first { $0.corrects != nil && !$0.isPrivate }!
        let queries = [
            "Can you check the \(vocabulary[900]) and \(vocabulary[1400]) before the next build?",
            "What did we decide about \(vocabulary[40]) \(vocabulary[41])?",
            "Please fix the window freeze after the chime at the end of a turn.",
            "Is the api still using dns over the vps, and does ios need the sdk?",
            "Résumé of the café façade work in Zürich, and the 日本語 copy.",
            obsolete[3].text,
            correction.text,
            privateNote.text,
            shared[shared.count / 2].text,
            "Thanks, sounds good. What do you think we should do now?",
            "\(vocabulary[2500]) \(vocabulary[3100]) \(vocabulary[3700]) \(vocabulary[12])s",
            "Update the sidebar pill avatars and the spider logo in the dark theme, then send the receipt bundle for review.",
        ]
        return BenchFixture(project: project, teamRoom: teamRoom, oneOnOne: oneOnOne, otherOneOnOne: otherOneOnOne, vocabulary: vocabulary, queries: queries)
    }

    func request(room: UUID, oneOnOne: Bool) -> MemoryRequest {
        MemoryRequest(project: project, notes: nil, requester: room, currentRoom: room, oneOnOne: oneOnOne, now: Self.now)
    }
}

func benchSHA(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined() }
func benchMilliseconds(_ start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }


/// The old MemoryRequest.prepare (68ec7981), step for step, through the old functions. Only the final
/// MemoryCapsule.select became `choose`, which is the same selection without recording it.
func referenceChoose(_ r: MemoryRequest, query: String) -> MemoryCapsule.Choice {
    let view = referenceTeammateView(r.libraryPages)
    let pages = view.filter { $0.librarySection != .vaults && !AlexandriaAgentWrite.isProtected($0) && !referenceIsOutdated($0) }
    let decisionsPage = DecisionsPage.page(id: r.project?.decisionsPageID, in: view)
    let all = r.notes ?? r.project?.memory ?? []
    let obsolete = referenceObsolete(all, room: r.requester)
    let pinned = r.pinnedPages(pages).filter { $0.id != decisionsPage?.id }.map { Recall.withoutObsolete($0, obsolete: obsolete) }
    let shownIDs = Set(pinned.map(\.id) + [decisionsPage?.id].compactMap { $0 })
    let waiting = Set(all.filter { $0.pending != nil }.map(\.id))
    let recallable = view.filter(AlexandriaReader.isRecallable).filter { page in
        !referenceIsOutdated(page) && !shownIDs.contains(page.id) && !waiting.contains(page.id) && page.title != ProjectMemory.recentTitle && page.title != ProjectMemory.indexTitle
            && !DailyPage.isDaily(page)
    }
    let found = Recall.pages(recallable, query: query, obsolete: obsolete)
    let recalled = found.map(\.page)
    let passages = Dictionary(found.map { ($0.page.id, $0.passage) }, uniquingKeysWith: { first, _ in first })
    let write = r.alexandriaWriteContext
    let room = TeamMemory.deliveredLimit
    let visible = all.filter { !$0.isOutdated && $0.visible(in: r.requester) }
    let decisions = DecisionsPage.briefing(page: decisionsPage, notes: visible, query: query, obsolete: obsolete)
    let future = r.libraryPages.filter { $0.librarySection == .shared && $0.title == AlexandriaAgentWrite.futureTitle && !referenceIsOutdated($0) }
    let extras = [write.utf16.count < room ? write : AlexandriaAgentWrite.briefLine,
                  ConversationStore.alexandriaMemoryContext(view: view, now: r.now, excluding: Set(all.map(\.id))),
                  DailyPage.context(r.libraryPages, now: r.now, canAdd: !r.oneOnOne, obsolete: obsolete)]
    return MemoryCapsule.choose(notes: visible, pinned: pinned, recalled: recalled, future: future, extras: extras, decisions: decisions, passages: passages)
}
/// The old DailyPage.obsolete, unchanged (a search per outdated note).
func referenceObsolete(_ notes: [MemoryNote], room: UUID?) -> [DailyPage.Obsolete] {
    notes.filter { $0.isOutdated && (room == nil ? !$0.isPrivate : $0.visible(in: room)) }.map { old in
        let next = notes.first { $0.corrects == old.id } ?? old.replacedBy.flatMap { id in notes.first { $0.id == id } }
        return DailyPage.Obsolete(text: old.text, replacement: next.flatMap { $0.visible(in: room ?? old.privateRoom) ? $0.text : nil })
    }
}
/// The old ProjectMemory.isOutdated, unchanged (lowercases the whole body first).
func referenceIsOutdated(_ page: LibraryPage) -> Bool {
    page.supersededBy != nil || (ProjectMemory.isRecord(page) && Data(page.body.lowercased().utf8).range(of: Data("resolution:".utf8)) != nil
        && page.body.components(separatedBy: "\n").contains { $0.trimmingCharacters(in: .whitespaces).lowercased() == ProjectMemory.outdatedMarker.lowercased() })
}

/// The old ProjectMemory.teammateView (68ec7981), unchanged: every briefing page searched for every header.
func referenceTeammateView(_ pages: [LibraryPage]) -> [LibraryPage] {
    guard !UserIdentity.sharesName else { return pages }
    let headers = pages.compactMap(referenceAuthorHeader)
    guard !headers.isEmpty else { return pages }
    return pages.map { page in
        if ProjectMemory.isRecord(page) {
            guard let header = referenceAuthorHeader(page) else { return page }
            var copy = page; copy.body = page.body.replacingOccurrences(of: header.generated, with: header.neutral)
            return copy
        }
        guard ProjectMemory.isBriefing(page) else { return page }
        var copy = page
        for header in headers where copy.body.contains(header.generated) {
            copy.body = copy.body.replacingOccurrences(of: header.generated, with: header.neutral)
        }
        return copy
    }
}
func referenceAuthorHeader(_ page: LibraryPage) -> (generated: String, neutral: String)? {
    let authorPrefix = ProjectMemory.authorPrefix
    guard ProjectMemory.isRecord(page), page.createdBy == ReplyScroll.userAuthor else { return nil }
    let lines = page.body.components(separatedBy: "\n")
    guard lines.first?.hasPrefix("# [") == true,
          let s = lines.indices.first(where: { $0 >= 2 && lines[$0 - 1].isEmpty && lines[$0].hasPrefix("Statement: ") }),
          s + 2 < lines.count, lines[s + 1].hasPrefix(authorPrefix), lines[s + 2].hasPrefix("Recorded: ") else { return nil }
    let value = String(lines[s + 1].dropFirst(authorPrefix.count))
    var labels: Set<String> = [MemoryNames.unnamedUser]
    let name = UserIdentity.name
    if !name.isEmpty { labels.insert(name) }
    let first = page.revision == 1 ? page.body : page.history.first { $0.revision == 1 }?.body
    if let line = first?.components(separatedBy: "\n").first(where: { $0.hasPrefix(authorPrefix) }) { labels.insert(String(line.dropFirst(authorPrefix.count))) }
    guard value != UserIdentity.unsharedLabel, labels.contains(value) else { return nil }
    let head = lines[...s].joined(separator: "\n")
    let tail = "\n" + lines[s + 2]
    return (head + "\n" + lines[s + 1] + tail, head + "\n" + authorPrefix + UserIdentity.unsharedLabel + tail)
}

@main struct RecallIndexTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, passes = 0
        func check(_ ok: Bool, _ label: @autoclosure () -> String) {
            if ok { passes += 1 } else { failures += 1; print("FAIL " + label()) }
        }
        func section(_ name: String, _ before: Int) { print((failures == before ? "PASS " : "FAIL ") + name) }

        // 1. Matching rules, fuzzed.
        var rng = BenchRandom(state: 0xF022_2026)
        let pieces = ["a", "b", "c", "d", "e", "i", "k", "n", "o", "r", "s", "t", "x", "z", "1", "4", "2026", " ", " ", " ", "-", ".", ",", "\n", "\r\n", "’", "·", "—", "“", "”",
                      "é", "e\u{301}", "ï", "i\u{308}", "ß", "İ", "\u{212A}", "Σ", "ς", "日本", "語", "\u{20E3}", "\u{600}", "👍🏽", "Å", "\u{212B}", "ﬁ", "Ω", "\u{2126}", "ǅ", "Ⅻ", "½", "\u{F900}", "\u{8C48}", "\u{1FBE}", "ι", "u\u{308}", "ü", "e\u{323}\u{301}", "ệ"]
        func fuzzText(_ n: Int) -> String { (0..<n).map { _ in pieces[rng.int(0..<pieces.count)] }.joined() }
        let before1 = failures
        let index = RecallIndex()
        var checkedTerms = 0, checkedRestates = 0
        for round in 0..<400 {
            let texts = (0..<8).map { _ in fuzzText(rng.int(5..<60)) }
            // Queries built from pieces of the texts' own words (so many terms do match), plus noise.
            var words: [String] = []
            for text in texts { words += text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init) }
            var queryWords: [String] = []
            for _ in 0..<6 {
                if !words.isEmpty, rng.chance(0.7) {
                    let w = words[rng.int(0..<words.count)]
                    let chars = Array(w)
                    let a = rng.int(0..<max(1, chars.count)), b = min(chars.count, a + rng.int(1..<8))
                    queryWords.append(rng.chance(0.5) ? w : String(chars[a..<b]))
                } else { queryWords.append(fuzzText(rng.int(1..<6))) }
            }
            if rng.chance(0.2) { queryWords.append(words.first.map { $0 + "s" } ?? "logos") }
            let query = queryWords.joined(separator: rng.chance(0.5) ? " " : ", ")
            let old = Recall.terms(query, corpus: texts, commonShare: 0.2)
            let session = index.session(obsolete: texts.prefix(3).enumerated().map { i, text in DailyPage.Obsolete(text: text, replacement: i == 1 ? texts[4] : nil) })
            let kept = texts.map(session.text)
            let new = session.terms(query, corpus: kept, commonShare: 0.2)
            check(new.terms.words == old.words && new.terms.weight == old.weight && new.terms.distinctive == old.distinctive, "terms of \(query.debugDescription) (round \(round))")
            for (text, entry) in zip(texts, kept) {
                let prepared = Recall.prepare(text)
                let expected = old.words.filter { Recall.matches($0, prepared) }
                check(session.found(new, in: entry) == expected, "found \(query.debugDescription) in \(text.debugDescription): \(session.found(new, in: entry)) vs \(expected)")
                let a = Recall.match(old, in: text), b = session.match(new, in: entry)
                check(a.score == b.score && a.distinctive == b.distinctive, "match score in \(text.debugDescription)")
                checkedTerms += expected.count
                // restates: each of the other texts against the three "obsolete" ones, old rule against new.
                let obsolete = texts.prefix(3).enumerated().map { i, t in DailyPage.Obsolete(text: t, replacement: i == 1 ? texts[4] : nil) }
                check(session.restater.restatesAny(text) == obsolete.contains { DailyPage.restates(text, $0) }, "restates \(text.debugDescription)")
                checkedRestates += 1
            }
            session.end()
        }
        // Real-shaped restatements: a correction changes a word or two; lines that say the old version.
        for _ in 0..<300 {
            let base = (0..<rng.int(3..<12)).map { _ in ["dock", "teal", "grey", "café", "naïve", "spider", "logo", "api", "dns", "Zürich", "日本語", "build", "release", "sidebar", "1999", "v2"][rng.int(0..<16)] }
            var changed = base; changed[rng.int(0..<changed.count)] = ["purple", "señal", "ios", "Kelvin", "façade"][rng.int(0..<5)]
            let old = DailyPage.Obsolete(text: base.joined(separator: " "), replacement: rng.chance(0.6) ? changed.joined(separator: " ") : nil)
            let session = index.session(obsolete: [old])
            for _ in 0..<6 {
                var mixed = base
                for i in stride(from: mixed.count - 1, to: 0, by: -1) { mixed.swapAt(i, rng.int(0..<(i + 1))) }
                let line = "- " + mixed.prefix(rng.int(1..<base.count + 1)).joined(separator: rng.chance(0.5) ? " " : ", ") + (rng.chance(0.3) ? " — Codex" : "")
                check(session.restater.restatesAny(line) == DailyPage.restates(line, old), "restates real-shaped \(line.debugDescription) vs \(old)")
                checkedRestates += 1
            }
            session.end()
        }
        print("  matched \(checkedTerms) term hits and \(checkedRestates) restatement answers")
        section("matching rules: every term and every restatement answer equals the old rule (fuzzed, awkward Unicode)", before1)

        // isOutdated and DailyPage.obsolete: the faster forms answer exactly as before.
        let before2 = failures
        for _ in 0..<2_000 {
            var body = fuzzText(rng.int(0..<40))
            if rng.chance(0.5) { body += ["\nResolution: superseded\n", "\n  RESOLUTION: SUPERSEDED  \n", "\nRESOLUTİON: superseded\n", "\nresolution:superseded\n", "Resolution: resolved", "\nresolution: superseded"][rng.int(0..<6)] }
            body += fuzzText(rng.int(0..<10))
            let page = LibraryPage(id: rng.uuid(), section: LibrarySection.shared.rawValue, title: ProjectMemory.knowledgePrefix + "2026-12 / x", body: body, createdBy: "Codex", createdAt: BenchFixture.now,
                                   updatedBy: "Codex", updatedAt: BenchFixture.now, revision: 1, history: [])
            check(ProjectMemory.isOutdated(page) == referenceIsOutdated(page), "isOutdated \(body.debugDescription)")
        }
        section("isOutdated: the in-place check answers exactly as lowercasing did (2,000 fuzzed pages)", before2)

        // teammateView: the new search gives exactly the old pages, on the full synthetic library and on
        // briefing pages built to be awkward (CRLF lines, copies cut mid-line, decomposed accents).
        let before2b = failures
        let big = try BenchFixture.make()
        let library = big.project.library ?? []
        print("  name sharing \(UserIdentity.sharesName ? "on" : "off"); \(library.filter { referenceAuthorHeader($0) != nil }.count) user note pages carry a generated Author line")
        check(!UserIdentity.sharesName, "test library has name sharing off (so teammateView rewrites)")
        let t0 = DispatchTime.now().uptimeNanoseconds
        let oldView = referenceTeammateView(library)
        let oldMS = benchMilliseconds(t0)
        let t1 = DispatchTime.now().uptimeNanoseconds
        let newView = ProjectMemory.teammateView(library)
        let newMS = benchMilliseconds(t1)
        check(oldView == newView, "teammateView on the 5,000-note library: identical pages")
        print("  TIMING teammateView, 5,023 pages: old \(String(format: "%.1f", oldMS)) ms, new \(String(format: "%.1f", newMS)) ms")
        let userPages = library.filter { referenceAuthorHeader($0) != nil }
        for round in 0..<60 {
            var pages = (0..<30).map { _ in userPages[rng.int(0..<userPages.count)] }
            var body = "# Memory / Recent\n\n"
            for page in pages.prefix(rng.int(1..<20)) {
                var copy = page.body
                switch rng.int(0..<6) {
                case 0: copy = copy.replacingOccurrences(of: "\n", with: "\r\n")
                case 1: copy = String(copy.prefix(max(1, copy.count / 2)))
                case 2: copy = "prefix text " + copy
                case 3: copy = copy.replacingOccurrences(of: "e", with: "e\u{301}")
                case 4: copy = copy.replacingOccurrences(of: "Statement: ", with: "Statement:  ")
                default: break
                }
                body += copy + (rng.chance(0.5) ? "\n\n" : "\n")
            }
            let recent = LibraryPage(id: rng.uuid(), section: LibrarySection.shared.rawValue, title: ProjectMemory.recentTitle, body: body, createdBy: "Silkwire", createdAt: BenchFixture.now,
                                     updatedBy: "Silkwire", updatedAt: BenchFixture.now, revision: 1, history: [])
            pages.append(recent)
            if referenceTeammateView(pages) != ProjectMemory.teammateView(pages) { check(false, "teammateView round \(round) differs") }
        }
        section("teammateView: the new search returns exactly the old pages (full library + 60 awkward briefing pages)", before2b)

        let fixture = try BenchFixture.make(notes: Int(ProcessInfo.processInfo.environment["SILKWIRE_EQUIV_NOTES"] ?? "") ?? 300, pages: 40, obsoleteScale: 0.15, seed: 0xABCD_0001)
        let notes = fixture.project.memory ?? []
        let before3 = failures
        for room in [nil, fixture.teamRoom, fixture.oneOnOne, fixture.otherOneOnOne] {
            check(DailyPage.obsolete(in: notes, room: room) == referenceObsolete(notes, room: room), "obsolete list for room \(String(describing: room))")
        }
        section("DailyPage.obsolete: same list as the old search, for every room kind", before3)

        // Every size the capsule measures while choosing is checked against the assembled text here.
        MemoryCapsule.verifyMeasure = true
        defer { MemoryCapsule.verifyMeasure = false }
        // 2 + 3. Old against new on a medium Project, many queries.
        var queries = fixture.queries
        let shared = notes.filter { !$0.isPrivate }
        for i in stride(from: 0, to: shared.count, by: max(1, shared.count / 10)) { queries.append(shared[i].text) }
        for _ in 0..<8 { queries.append((0..<rng.int(1..<7)).map { _ in fixture.vocabulary[rng.int(0..<fixture.vocabulary.count)] }.joined(separator: " ")) }
        let before4 = failures
        var compared = 0, differing: [String] = []
        let shared4 = RecallIndex()
        for query in queries {
            for (room, oneOnOne) in [(fixture.teamRoom, false), (fixture.oneOnOne, true), (fixture.otherOneOnOne, true)] {
                let request = fixture.request(room: room, oneOnOne: oneOnOne)
                let old = referenceChoose(request, query: query).selection
                let new = request.choose(query: query, index: shared4).selection
                compared += 1
                if old.text != new.text || old.manifest != new.manifest || old.omissions.map(\.line) != new.omissions.map(\.line) {
                    differing.append(String(query.prefix(60)))
                    if differing.count <= 3 {
                        let a = old.text.components(separatedBy: "\n"), b = new.text.components(separatedBy: "\n")
                        let first = zip(a, b).enumerated().first { $0.element.0 != $0.element.1 }
                        print("  DIFF query \(query.prefix(60).debugDescription) room \(oneOnOne ? "one-on-one" : "team"): line \(first?.offset ?? min(a.count, b.count))\n   old: \(first?.element.0.prefix(200) ?? "<end>")\n   new: \(first?.element.1.prefix(200) ?? "<end>")")
                    }
                }
            }
        }
        check(differing.isEmpty, "\(differing.count) of \(compared) briefings differ")
        print("  compared \(compared) whole briefings (\(queries.count) queries × team, own one-on-one, other one-on-one)")
        section("same briefings: new choose equals the old prepare for every query and room (text, manifest, omissions)", before4)

        // 4. Forgotten, corrected, private.
        let before5 = failures
        let full = try BenchFixture.make()
        let all = full.project.memory ?? []
        let correctedIDs = Set(all.compactMap(\.corrects))
        let corrected = all.filter { $0.isOutdated && correctedIDs.contains($0.id) }
        let privateNotes = all.filter(\.isPrivate)
        let teamIndex = RecallIndex()
        var correctedChecks = 0, privateChecks = 0
        for old in corrected.prefix(12) {
            let request = full.request(room: old.privateRoom ?? full.teamRoom, oneOnOne: old.privateRoom != nil)
            let briefing = request.choose(query: old.text, index: teamIndex).selection
            check(!briefing.manifest.notes.contains(old.id), "a corrected note never travels as a note (\(old.id))")
            check(!briefing.text.contains("note \(old.id.uuidString)"), "a corrected note's entry is not in the text")
            let correction = all.first { $0.corrects == old.id }!
            check(briefing.manifest.notes.contains(correction.id) || briefing.manifest.omittedNotes > 0, "its correction travels (or is counted as left out for space)")
            correctedChecks += 1
        }
        // Forget: the note and its page are gone from the Project (as forgetMemory leaves it).
        // Compared with the old code on the medium Project (an old briefing on the full one takes minutes).
        var forgetting = fixture.project
        let gone = notes.filter { !$0.isPrivate && !$0.isOutdated && $0.corrects == nil }.suffix(5)
        let goneIDs = Set(gone.map(\.id))
        forgetting.memory?.removeAll { goneIDs.contains($0.id) }
        forgetting.library?.removeAll { goneIDs.contains($0.id) }
        for note in gone {
            let request = MemoryRequest(project: forgetting, notes: nil, requester: fixture.teamRoom, currentRoom: fixture.teamRoom, oneOnOne: false, now: BenchFixture.now)
            let briefing = request.choose(query: note.text, index: teamIndex).selection
            check(!briefing.manifest.notes.contains(note.id) && !briefing.manifest.pages.contains { $0.id == note.id } && !briefing.text.contains(note.id.uuidString), "a forgotten note never travels (\(note.id))")
            check(briefing.text == referenceChoose(request, query: note.text).selection.text, "after Forget, the same briefing as the old code")
        }
        for note in privateNotes.prefix(20) {
            let team = full.request(room: full.teamRoom, oneOnOne: false).choose(query: note.text, index: teamIndex).selection
            check(!team.manifest.notes.contains(note.id) && !team.text.contains(note.id.uuidString), "a one-on-one note never reaches the team room (\(note.id))")
            let other = note.privateRoom == full.oneOnOne ? full.otherOneOnOne : full.oneOnOne
            let elsewhere = full.request(room: other, oneOnOne: true).choose(query: note.text, index: teamIndex).selection
            check(!elsewhere.manifest.notes.contains(note.id) && !elsewhere.text.contains(note.id.uuidString), "nor another one-on-one")
            privateChecks += 1
        }
        // Every team briefing above and below: no private note at all.
        let privateIDs = Set(privateNotes.map(\.id))
        for query in full.queries {
            let team = full.request(room: full.teamRoom, oneOnOne: false).choose(query: query, index: teamIndex).selection
            check(team.manifest.notes.allSatisfy { !privateIDs.contains($0) } && !privateIDs.contains { team.text.contains($0.uuidString) }, "team briefing for \(query.prefix(40)) holds no private note")
        }
        print("  \(correctedChecks) corrected, \(gone.count) forgotten, \(privateChecks) private notes checked")
        section("forgotten and corrected notes never travel; one-on-one notes never reach a shared room", before5)

        MemoryCapsule.verifyMeasure = false   // timing runs as the app does
        // 5. Timing on 5,000 notes + 200 pages.
        let before6 = failures
        let timed = RecallIndex()
        var cold = 0.0, warm: [Double] = []
        for (n, query) in full.queries.enumerated() {
            let request = full.request(room: full.teamRoom, oneOnOne: false)
            let start = DispatchTime.now().uptimeNanoseconds
            _ = request.choose(query: query, index: timed)
            let ms = benchMilliseconds(start)
            if n == 0 { cold = ms } else { warm.append(ms) }
        }
        let sorted = warm.sorted()
        print("  TIMING index briefing, 5,250 notes + 5,023 pages: first (builds the index) \(String(format: "%.0f", cold)) ms; then median \(String(format: "%.1f", sorted[sorted.count / 2])) ms, max \(String(format: "%.1f", sorted.last!)) ms over \(warm.count) queries")
        let counts = timed.counts
        print("  index holds \(counts.texts) texts, \(counts.pages) pages, \(counts.words) words")
        let over = warm.filter { $0 >= 100 }.count
        print("  \(over) of \(warm.count) briefings after the first took 100 ms or more (slowest \(String(format: "%.1f", sorted.last!)) ms)")
        check(sorted[sorted.count / 2] < 100, "a briefing after the first takes under 100 ms (median \(String(format: "%.1f", sorted[sorted.count / 2])) ms)")
        section("one briefing on 5,000 notes + 200 pages under 100 ms with the kept index (median; slowest printed above)", before6)

        print("\(passes) checks passed, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
