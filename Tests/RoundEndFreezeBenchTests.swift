import Foundation
import CryptoKit

// round-end-freeze-fix: one briefing on identical synthetic data (5,000 notes + 200 pages), timed on
// the old build and on the new one. Nothing here reads a real library: every note, page and ID comes
// from a seeded generator, so both builds see byte-identical input and their briefings can be compared.
//
// This file compiles against both 68ec7981 and the fix (it only calls MemoryRequest.prepare and its
// closure, which both have). Golden output: SILKWIRE_RECALL_GOLDEN (a path) receives every briefing.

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
/// The manifest's JSON with sorted keys (its dictionary order changes from run to run).
func benchCanonical(_ json: String) -> String {
    guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return json }
    return String(decoding: data, as: UTF8.self)
}
func benchMilliseconds(_ start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }

@main struct RoundEndFreezeBenchTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let build = ProcessInfo.processInfo.environment["SILKWIRE_BENCH_LABEL"] ?? "this build"
        let env = ProcessInfo.processInfo.environment
        let made = DispatchTime.now().uptimeNanoseconds
        let fixture = try BenchFixture.make(notes: Int(env["SILKWIRE_BENCH_NOTES"] ?? "") ?? 5_000, pages: Int(env["SILKWIRE_BENCH_PAGES"] ?? "") ?? 200,
                                            obsoleteScale: Double(env["SILKWIRE_BENCH_OBSOLETE_SCALE"] ?? "") ?? 1)
        let queryLimit = Int(env["SILKWIRE_BENCH_QUERIES"] ?? "") ?? fixture.queries.count
        let rooms = env["SILKWIRE_BENCH_ROOMS"] == "team" ? 1 : 2
        let memory = fixture.project.memory ?? [], library = fixture.project.library ?? []
        print("FIXTURE | \(memory.count) notes (\(memory.filter(\.isOutdated).count) obsolete, \(memory.filter(\.isPrivate).count) private, \(memory.filter { $0.corrects != nil }.count) corrections) | \(library.count) library pages (\(library.filter(ProjectMemory.isRecord).count) note pages + \(library.count - library.filter(ProjectMemory.isRecord).count) others) | built in \(String(format: "%.0f", benchMilliseconds(made))) ms")
        print("FIXTURE SHA | " + benchSHA(memory.map { $0.id.uuidString + $0.text }.joined() + library.map { $0.title + "\n" + $0.body }.sorted().joined()))   // Recent and Index get a new random ID each run; their text does not

        if let path = env["SILKWIRE_FIXTURE_DUMP"], path.hasPrefix("/") {
            let dump = memory.map { $0.id.uuidString + " " + $0.text }.joined(separator: "\n") + "\n=====\n"
                + library.sorted { $0.id.uuidString < $1.id.uuidString }.map { "### " + $0.id.uuidString + " " + $0.title + "\n" + $0.body }.joined(separator: "\n")
            try dump.write(to: URL(fileURLWithPath: path), atomically: true, encoding: .utf8)
        }
        var golden = ""
        var prepareTimes: [Double] = [], selectTimes: [Double] = []
        for (number, query) in fixture.queries.prefix(queryLimit).enumerated() {
            for (label, room, oneOnOne) in [("team", fixture.teamRoom, false), ("one-on-one", fixture.oneOnOne, true)].prefix(rooms) {
                let request = fixture.request(room: room, oneOnOne: oneOnOne)
                let start = DispatchTime.now().uptimeNanoseconds
                let prepared = request.prepare(query: query)
                let prepareMS = benchMilliseconds(start)
                let selectStart = DispatchTime.now().uptimeNanoseconds
                let selection = prepared()
                let selectMS = benchMilliseconds(selectStart)
                prepareTimes.append(prepareMS); selectTimes.append(selectMS)
                print("TIMING | \(build) | query \(number) \(label) | prepare \(String(format: "%.1f", prepareMS)) ms | select \(String(format: "%.1f", selectMS)) ms | briefing \(selection.text.utf16.count) chars | sha \(benchSHA(selection.text))")
                golden += "=== query \(number) \(label)\n" + selection.text + "\n--- manifest\n" + benchCanonical(selection.manifest.json) + "\n--- omissions\n" + selection.omissions.map(\.line).joined(separator: "\n") + "\n"
            }
        }
        func median(_ values: [Double]) -> Double { let s = values.sorted(); return s[s.count / 2] }
        print("SUMMARY | \(build) | prepare median \(String(format: "%.1f", median(prepareTimes))) ms, max \(String(format: "%.1f", prepareTimes.max()!)) ms | select median \(String(format: "%.1f", median(selectTimes))) ms, max \(String(format: "%.1f", selectTimes.max()!)) ms")
        print("GOLDEN SHA | \(build) | " + benchSHA(golden))
        if let path = ProcessInfo.processInfo.environment["SILKWIRE_RECALL_GOLDEN"], path.hasPrefix("/") {
            try golden.write(to: URL(fileURLWithPath: path), atomically: true, encoding: .utf8)
            print("GOLDEN written to " + path)
        }
    }
}
