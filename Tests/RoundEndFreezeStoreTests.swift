import Foundation
import AppKit
import CryptoKit

// round-end-freeze-fix: the end of a turn, through the real store, NativeRoom and follow-up planner,
// with scripted teammates and the synthetic 5,000-note Project (SQLite library, as the Staging app uses).
// Nothing reads a real library and no provider is contacted.
//
// A. A turn that hands off to another teammate and a turn that ends the round: neither blocks the
//    window. Measured two ways: the whole synchronous end of a turn (the finished event as the transport
//    delivers it, chime, save and follow-up planning included), and the longest gap a 1 ms main-thread
//    ticker sees. The ending turn prepares no briefing at all.
// B. Stop while a briefing is being prepared: never sent, the conversation never restarts.
// C. Room switch while a briefing is being prepared: the original room keeps going in its own session;
//    nothing lands in the newly selected room.
// D. The briefing reaches its intended recipient when they start, even when it finishes late; a briefing
//    whose recipient will not speak next (a newer message came first) is discarded, never delivered to
//    someone else.
// E. Fresh changes: a note saved in the turn that just finished, and a note forgotten while the briefing
//    was being prepared, are both right in the very next briefing.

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


@MainActor final class FreezeTeammate: NativeAgentTransport {
    let agent: String
    let room: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    var reply: (String) -> String = { _ in "Agreed." }
    /// Main-thread time of each finished event (everything the app does synchronously when a reply ends).
    static var endings: [(agent: String, ms: Double)] = []
    init(_ agent: String, room: String) { self.agent = agent; self.room = room }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        let answer = reply(text)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(20))
            guard let self, let handler = self.eventHandler else { return }
            handler(.delta(answer))
            try? await Task.sleep(for: .milliseconds(20))
            let start = DispatchTime.now().uptimeNanoseconds
            handler(.finished(status: "completed", message: nil))
            Self.endings.append((self.agent, benchMilliseconds(start)))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

/// Holds the briefing whose message contains `word` until released (off the main thread).
final class BriefingGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var word: String?, entered = false, released = false
    /// Holds the next briefing whose message contains `word` (a handoff's "handed you the floor").
    func arm(_ word: String = "handed you the floor") { condition.lock(); self.word = word; entered = false; released = false; condition.unlock() }
    var isHolding: Bool { condition.lock(); defer { condition.unlock() }; return entered && !released }
    func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
    func pass(_ query: String) {
        condition.lock(); defer { condition.unlock() }
        guard let word, query.contains(word) else { return }
        self.word = nil; entered = true
        let deadline = Date().addingTimeInterval(30)
        while !released { guard condition.wait(until: deadline) else { return } }
    }
}

/// The longest stretch the main thread was unavailable, seen by a 1 ms ticker.
@MainActor final class StallMonitor {
    /// Each run has its own number, so a ticker left from an earlier run never records into this one.
    private var run = 0
    private(set) var gaps: [Double] = []
    func start() {
        run += 1; gaps = []
        let mine = run
        Task { @MainActor in
            var last = DispatchTime.now().uptimeNanoseconds
            while self.run == mine {
                try? await Task.sleep(for: .milliseconds(1))
                guard self.run == mine else { return }
                let now = DispatchTime.now().uptimeNanoseconds
                self.gaps.append(Double(now - last) / 1_000_000); last = now
            }
        }
    }
    func stop() -> (max: Double, over16: Int, samples: Int) { run += 1; return (gaps.max() ?? 0, gaps.filter { $0 > 16 }.count, gaps.count) }
}

/// Wraps the library's real persister: can hold each write, or fail it, and remembers what landed.
final class WatchedPersister: WorkspacePersister, @unchecked Sendable {
    private let base: WorkspacePersister
    private let lock = NSLock()
    private var _delay: TimeInterval = 0, _failing = false, _failed = 0
    private var _landed: [(revision: UInt64, workspace: ConversationWorkspace)] = []
    init(_ base: WorkspacePersister) { self.base = base }
    var delay: TimeInterval { get { lock.withLock { _delay } } set { lock.withLock { _delay = newValue } } }
    var failing: Bool { get { lock.withLock { _failing } } set { lock.withLock { _failing = newValue } } }
    var failed: Int { lock.withLock { _failed } }
    var landed: [(revision: UInt64, workspace: ConversationWorkspace)] { lock.withLock { _landed } }
    func persist(_ workspace: ConversationWorkspace, revision: UInt64) throws {
        let wait = delay
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        if failing { lock.withLock { _failed += 1 }; throw CocoaError(.fileWriteOutOfSpace) }
        try base.persist(workspace, revision: revision)
        lock.withLock { _landed.append((revision, workspace)) }
    }
}

@main struct RoundEndFreezeStoreTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        var failures = 0
        func check(_ ok: Bool, _ label: String) { print((ok ? "PASS " : "FAIL ") + label); if !ok { failures += 1 } }
        var storeRef: ConversationStore?
        func wait(_ label: String, seconds: Double = 60, _ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < deadline else {
                    if let store = storeRef {
                        for m in store.conversation.messages.suffix(10) { print("   DUMP \(m.author) [\(m.state)] \(m.detail ?? "") :: \(m.text.prefix(80).replacingOccurrences(of: "\n", with: " "))") }
                        print("   DUMP status=\(store.status) busy=\(store.busy) stopping=\(store.stopping)")
                    }
                    print("FAIL timed out: " + label); failures += 1
                    return
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let gate = BriefingGate()
        MemoryRequest.beforeChoosing = { gate.pass($0) }
        let oldBrief = AgentBriefing.folderOverride
        defer { AgentBriefing.folderOverride = oldBrief; MemoryRequest.beforeChoosing = nil }

        // The synthetic Project: 5,000 notes + 200 pages, plus one decision note this suite asks about.
        var fixture = try BenchFixture.make()
        let token = "quokkadock"
        var marked = MemoryNote(kind: "decision", text: "The \(token) panel keeps its teal border in every theme.", author: "Codex")
        marked.id = UUID(); marked.createdAt = BenchFixture.now.addingTimeInterval(-600)
        fixture.project.memory?.append(marked)
        fixture.project.library = try ProjectMemory.updatedPages(fixture.project.library ?? [], notes: [marked], roomID: fixture.teamRoom, requestID: nil, now: BenchFixture.now)
        var project = fixture.project
        project.participants = ["claude", "codex", "eve"]
        var team = Conversation(); team.id = fixture.teamRoom; team.projectID = project.id; team.title = "Collaboration"; team.recipient = "claude,codex,eve"
        var breakroom = Conversation(); breakroom.projectID = project.id; breakroom.title = "Breakroom"; breakroom.recipient = "claude"
        breakroom.messages = [Message(author: "Jason", text: "Breakroom history", state: "sent")]

        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("RoundEndFreeze-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You")
        var preferences = WorkspacePreferences(); preferences.localOpenClawDisplayName = "Eve"
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team, breakroom], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        var transports: [String: FreezeTeammate] = [:]   // "agent@room"
        let environment = WorkspaceEnvironment(staging: true, library: library)
        let store = ConversationStore(directory: library, transportFactory: { agent, room in
            let t = FreezeTeammate(agent, room: room); transports[agent + "@" + room] = t; return t
        }, environment: environment, workspaceSandbox: environment, sqlite: true)
        guard store.storageError == nil else { print("FAIL library: \(store.storageError!)"); exit(1) }
        storeRef = store
        var chimes: [String] = []
        store.completionHandler = { chimes.append($0) }
        store.setBackgroundRoom(true)
        await store.start()
        let everyone = ["claude", "codex", "eve"]
        try await wait("room connects") { !store.connecting && everyone.allSatisfy { store.seats[$0]?.state == "connected" } }
        let teamKey = team.id.uuidString.lowercased(), breakKey = breakroom.id.uuidString.lowercased()
        func teammate(_ agent: String, _ room: String = teamKey) -> FreezeTeammate? { transports[agent + "@" + room] ?? transports.first { $0.key.hasPrefix(agent + "@") && $0.value.room.lowercased() == room }?.value }
        let handed = "handed you the floor"
        func handoffs(_ agent: String, _ room: String = teamKey) -> [String] { teammate(agent, room)?.prompts.filter { $0.contains(handed) } ?? [] }
        func send(_ text: String, to recipients: String = "claude,codex,eve") { store.conversation.recipient = recipients; store.conversation.draft = text; store.send() }
        func chimeIns() -> [Message] { store.conversation.messages.filter { $0.author == "Silkwire" && $0.detail == ConversationStore.chimeInDetail } }
        func slowestEnding() -> Double { FreezeTeammate.endings.map(\.ms).max() ?? -1 }
        /// Whether `prompt` carries the briefing chosen for `message` in the team room now: the parts
        /// chosen for that message travel in full every time (matching entries, user corrections).
        let checkIndex = RecallIndex()   // the test's own, so its checks never touch the app's
        func carriesBriefing(_ prompt: String?, for message: String) -> Bool {
            guard let prompt, prompt.contains("PROJECT MEMORY") else { return false }
            let expected = store.memoryRequest(forRoom: team.id).choose(query: message, index: checkIndex).selection.text
            let lines = expected.components(separatedBy: "\n").filter { $0.hasPrefix("Matches this request:") || $0.hasPrefix("- [") && $0.contains("corrects ") }
            return !lines.isEmpty && lines.allSatisfy(prompt.contains)
        }
        func reset() { for t in transports.values { t.reply = { $0.contains(handed) ? "Noted, thanks." : "Agreed." } } }
        let index = RecallIndex.shared
        print("Synthetic Project: \((project.memory ?? []).count) notes, \((project.library ?? []).count) pages; SQLite library")

        // Warm up: the first briefing builds the index (off the main thread).
        reset()
        send("Warm up: what is the plan for the dock?")
        try await wait("warm-up turn") { !store.busy && store.conversation.messages.filter { $0.state == "completed" }.count >= 3 }
        try await Task.sleep(for: .milliseconds(300))
        print("  index after warm-up: \(index.counts)")
        // What the main thread does at the end of every turn, measured on its own.
        for _ in 0..<3 {
            var t = DispatchTime.now().uptimeNanoseconds
            _ = store.save()
            let saveMS = benchMilliseconds(t)
            t = DispatchTime.now().uptimeNanoseconds
            _ = store.refreshProjectMemory(persist: false)
            let refreshMS = benchMilliseconds(t)
            print("  PROBE main thread: save() \(String(format: "%.1f", saveMS)) ms (SQLite library, waits for the write); refreshProjectMemory \(String(format: "%.1f", refreshMS)) ms")
            let current = store.projects.first { $0.id == project.id }!
            let pages = current.library ?? [], notes = current.memory ?? []
            t = DispatchTime.now().uptimeNanoseconds; _ = ProjectMemory.recentBody(pages, now: Date()); let recentMS = benchMilliseconds(t)
            t = DispatchTime.now().uptimeNanoseconds; _ = ProjectMemory.indexBody(pages, now: Date()); let indexMS = benchMilliseconds(t)
            t = DispatchTime.now().uptimeNanoseconds; let updated = try ProjectMemory.updatedPages(pages, notes: notes, roomID: nil, requestID: nil, now: Date()); let updateMS = benchMilliseconds(t)
            t = DispatchTime.now().uptimeNanoseconds; let same = updated == pages; let compareMS = benchMilliseconds(t)
            print("  PROBE refresh parts: recentBody \(String(format: "%.1f", recentMS)) ms, indexBody \(String(format: "%.1f", indexMS)) ms, updatedPages \(String(format: "%.1f", updateMS)) ms, compare \(String(format: "%.1f", compareMS)) ms (same \(same))")
        }

        // A1. A turn that hands off to another teammate.
        reset()
        teammate("claude")?.reply = { $0.contains(handed) ? "Noted." : "Patch is in. @Codex can you double-check the \(token) border before release?" }
        FreezeTeammate.endings = []
        var sessions = index.counts.sessions
        let monitor = StallMonitor()
        var sendStart = DispatchTime.now().uptimeNanoseconds
        send("Please patch the panel border.")
        print("  TIMING Jason's send (main thread, before the turn): \(String(format: "%.1f", benchMilliseconds(sendStart))) ms")
        monitor.start()
        try await wait("Codex gets the handoff") { handoffs("codex").count == 1 }
        try await wait("handoff turn settles") { !store.busy }
        try await Task.sleep(for: .milliseconds(200))
        var stall = monitor.stop()
        let handoffEnd = slowestEnding()
        print("  endings: \(FreezeTeammate.endings.map { "\($0.agent) \(String(format: "%.1f", $0.ms))" }.joined(separator: ", "))")
        print("  TIMING handoff turn: Claude's finished event took \(String(format: "%.1f", handoffEnd)) ms on the main thread (chime, save, follow-up planning); longest main-thread gap \(String(format: "%.1f", stall.max)) ms over \(stall.samples) ticks, \(stall.over16) over 16 ms")
        check(handoffEnd >= 0 && handoffEnd < 16, "handoff turn: the end of Claude's turn holds the main thread under 16 ms (\(String(format: "%.1f", handoffEnd)) ms)")
        check(stall.max < 18, "handoff turn: no main-thread gap of 16 ms or more (longest \(String(format: "%.1f", stall.max)) ms, 1 ms ticker)")
        check(index.counts.sessions - sessions == 2, "Jason's message and the handoff each prepared one briefing (\(index.counts.sessions - sessions))")
        if ProcessInfo.processInfo.environment["SILKWIRE_DUMP_HANDOFF"] == "1" {
            print("  DEBUG chime-in text: \(chimeIns().last?.text ?? "none")")
            print("  DEBUG Codex handoff prompt:\n" + (handoffs("codex").first ?? "none"))
        }
        check(carriesBriefing(handoffs("codex").first, for: chimeIns().last?.text ?? ""), "the handoff's own briefing reached Codex")
        check(chimes.contains("Collaboration"), "the chime played")

        // A2. A turn that ends the round.
        reset()
        FreezeTeammate.endings = []
        sessions = index.counts.sessions
        let before = handoffs("codex").count + handoffs("eve").count
        sendStart = DispatchTime.now().uptimeNanoseconds
        send("Thanks, that's all for now.")
        print("  TIMING Jason's send (main thread, before the turn): \(String(format: "%.1f", benchMilliseconds(sendStart))) ms")
        monitor.start()
        try await wait("ending turn settles") { !store.busy && FreezeTeammate.endings.count >= 3 }
        try await Task.sleep(for: .milliseconds(300))
        stall = monitor.stop()
        let endingEnd = slowestEnding()
        print("  endings: \(FreezeTeammate.endings.map { "\($0.agent) \(String(format: "%.1f", $0.ms))" }.joined(separator: ", "))")
        print("  TIMING ending turn: Claude's finished event took \(String(format: "%.1f", endingEnd)) ms on the main thread; longest main-thread gap \(String(format: "%.1f", stall.max)) ms, \(stall.over16) over 16 ms")
        check(endingEnd >= 0 && endingEnd < 16, "ending turn: the end of the turn holds the main thread under 16 ms (\(String(format: "%.1f", endingEnd)) ms)")
        check(stall.max < 18, "ending turn: no main-thread gap of 16 ms or more (longest \(String(format: "%.1f", stall.max)) ms)")
        check(index.counts.sessions - sessions == 1, "ending turn: no briefing at all after it (only Jason's own message prepared one: \(index.counts.sessions - sessions))")
        check(handoffs("codex").count + handoffs("eve").count == before, "nobody else was asked to speak")

        // B. Stop while the briefing is being prepared.
        reset()
        gate.arm()
        teammate("claude")?.reply = { $0.contains(handed) ? "Noted." : "Done. @Codex stopgate: please verify." }
        var codexBefore = handoffs("codex").count
        send("Patch it again.")
        try await wait("briefing held mid-preparation") { gate.isHolding }
        let chimeIn = chimeIns().last
        store.stop()
        gate.release()
        try await wait("stopped follow-up settles") { !store.busy }
        try await Task.sleep(for: .milliseconds(1_000))
        check(handoffs("codex").count == codexBefore, "Stop during briefing prep: Codex never received the handoff")
        let settled = store.conversation.messages.first { $0.id == chimeIn?.id }
        check(settled?.state == "failed" && settled?.detail?.contains("stopped before dispatch") == true, "the handoff is marked not sent (\(settled?.state ?? "missing"), \(settled?.detail ?? ""))")
        check(!store.busy && !store.stopping, "the room is idle; nothing restarted")
        let quiet = transports.values.map(\.prompts.count).reduce(0, +)
        try await Task.sleep(for: .milliseconds(800))
        check(transports.values.map(\.prompts.count).reduce(0, +) == quiet, "no teammate was sent anything after the Stop")

        // C. Room switch while the briefing is being prepared.
        reset()
        gate.arm()
        teammate("claude")?.reply = { $0.contains(handed) ? "Noted." : "Done. @Codex switchgate: please verify the \(token) border." }
        teammate("codex")?.reply = { $0.contains(handed) ? "Verified in the original room." : "Agreed." }
        codexBefore = handoffs("codex").count
        let breakBefore = store.savedConversation(breakroom.id)?.messages.count ?? 0
        send("One more patch.")
        try await wait("briefing held for the switch") { gate.isHolding }
        let switched = store.selectConversation(breakroom.id)
        check(switched && store.conversation.id == breakroom.id, "switched to the Breakroom while the briefing was prepared (\(store.roomSwitchNotice ?? ""))")
        gate.release()
        try await wait("Codex answers in the original room") {
            store.savedConversation(team.id)?.messages.contains { $0.author == "Codex" && $0.text == "Verified in the original room." && $0.state == "completed" } == true
        }
        check(handoffs("codex").count == codexBefore + 1, "the original room's conversation kept going: Codex got the handoff there")
        check(carriesBriefing(handoffs("codex").last, for: chimeIns().last?.text ?? ""), "with its briefing")
        check(store.savedConversation(breakroom.id)?.messages.count == breakBefore, "nothing was delivered into the Breakroom")
        check(transports.filter { $0.value.room.lowercased() == breakKey }.allSatisfy { $0.value.prompts.isEmpty }, "no Breakroom teammate was sent anything")
        _ = store.selectConversation(team.id)
        try await wait("back in Collaboration") { store.conversation.id == team.id && !store.connecting }
        try await wait("Collaboration idle") { !store.busy }

        // D1. A briefing that finishes late still reaches its intended recipient when they start.
        reset()
        gate.arm()
        teammate("claude")?.reply = { $0.contains(handed) ? "Noted." : "Done. @Eve holdgate: is the \(token) border right?" }
        let eveBefore = handoffs("eve").count, codexHandoffs = handoffs("codex").count, claudeHandoffs = handoffs("claude").count
        send("Patch the border once more.")
        try await wait("briefing held") { gate.isHolding }
        try await Task.sleep(for: .milliseconds(400))
        check(handoffs("eve").count == eveBefore, "nothing is sent to Eve before her briefing is ready")
        gate.release()
        try await wait("Eve gets her handoff") { handoffs("eve").count == eveBefore + 1 }
        check(carriesBriefing(handoffs("eve").last, for: chimeIns().last?.text ?? ""), "the late briefing was delivered to Eve, its intended recipient, when she started")
        check(handoffs("codex").count == codexHandoffs && handoffs("claude").count == claudeHandoffs, "no other teammate was handed the floor")
        try await wait("idle") { !store.busy }

        // D2. Its recipient will not speak next (a newer message came first): discarded, never misdelivered.
        reset()
        gate.arm()
        teammate("claude")?.reply = { $0.contains(handed) ? "Noted." : "Done. @Codex supersedegate: please verify." }
        codexBefore = handoffs("codex").count
        let eveCount = teammate("eve")?.prompts.count ?? 0, eveHandoffs = handoffs("eve").count
        send("Patch the logo.")
        try await wait("briefing held") { gate.isHolding }
        let supersededChime = chimeIns().last
        check(supersededChime?.requestId != nil, "the handoff to Codex is reserved, waiting for its briefing")
        send("Eve, a different question: what colour is the sidebar?", to: "eve")
        gate.release()
        try await wait("Eve answers the newer message") { (teammate("eve")?.prompts.count ?? 0) > eveCount && !store.busy }
        try await Task.sleep(for: .milliseconds(500))
        check(handoffs("codex").count == codexBefore, "the superseded handoff was discarded: Codex was not sent it")
        check(handoffs("eve").count == eveHandoffs, "nor was it given to Eve, who spoke next")

        // E. Fresh changes: a note saved in the turn that just finished, and one forgotten mid-preparation.
        reset()
        let fresh = "wombatlatch"
        teammate("claude")?.reply = { $0.contains(handed) ? "Noted." : "Decided.\n<<REMEMBER {\"kind\":\"decision\",\"text\":\"The \(fresh) toggle ships off by default after the handed floor discussion.\"}>>\n@Codex please confirm the \(fresh) toggle." }
        codexBefore = handoffs("codex").count
        send("Decide the toggle default.")
        try await wait("Codex gets the handoff after the note") { handoffs("codex").count == codexBefore + 1 }
        let saved = store.projects.first { $0.id == project.id }?.memory?.first { $0.text.contains(fresh) }
        check(saved != nil, "Claude's note was saved in that turn")
        let freshPrompt = handoffs("codex").last ?? ""
        let expectedFresh = store.memoryRequest(forRoom: team.id).choose(query: chimeIns().last?.text ?? "", index: checkIndex).selection
        print("  fresh note in the briefing chosen now: notes \(saved.map { expectedFresh.manifest.notes.contains($0.id) } == true), pages \(saved.map { id in expectedFresh.manifest.pages.contains { $0.id == id.id } } == true); in Codex's prompt: id \(saved.map { freshPrompt.contains($0.id.uuidString) } == true)")
        let freshChosen = saved.map { id in expectedFresh.manifest.notes.contains(id.id) || expectedFresh.manifest.pages.contains { $0.id == id.id } } == true
        check(freshChosen && saved.map { freshPrompt.contains($0.id.uuidString) } == true, "the very next briefing (Codex's) carries the note saved in the turn that just finished")
        try await wait("idle") { !store.busy }

        reset()
        gate.arm()
        teammate("claude")?.reply = { $0.contains(handed) ? "Noted." : "@Codex forgetgate: check the \(token) border." }
        codexBefore = handoffs("codex").count
        let rechosen = store.briefingRechosen
        send("Check it once more.")
        try await wait("briefing held") { gate.isHolding }
        store.forgetMemory(marked, projectID: project.id)
        check(store.projects.first { $0.id == project.id }?.memory?.contains { $0.id == marked.id } == false, "the note was forgotten while the briefing was prepared")
        gate.release()
        try await wait("Codex gets the handoff") { handoffs("codex").count == codexBefore + 1 }
        check(handoffs("codex").last?.contains(marked.id.uuidString) == false && handoffs("codex").last?.contains("teal border in every theme") == false, "the forgotten note is not in the very next briefing")
        check(store.briefingRechosen > rechosen, "the briefing was chosen again (off the main thread) after the Forget")
        try await wait("idle") { !store.busy }
        print("  index at the end: \(index.counts)")

        // F. The Project changes at every check, the last one included: the briefing sent is still fresh.
        reset()
        let live = (store.projects.first { $0.id == project.id }?.memory ?? []).filter { !$0.isPrivate && !$0.isOutdated && $0.corrects == nil }
        var target: MemoryNote?
        for note in live.suffix(60) {
            let choice = store.memoryRequest(forRoom: team.id).choose(query: note.text, index: checkIndex)
            if choice.selection.text.contains(note.id.uuidString) { target = note; break }
        }
        check(target != nil, "found a note its own words bring into the briefing")
        if let target {
            let others = Array(live.filter { $0.id != target.id }.prefix(4))
            let snapshot = store.memoryRequest(forRoom: team.id)
            let first = snapshot.choose(query: target.text, index: checkIndex)
            var asked = 0
            let sent = await store.freshBriefing(first, snapshot: snapshot, stamp: -1, query: target.text, room: team.id) {
                asked += 1
                if asked <= 4 { store.forgetMemory(others[asked - 1], projectID: project.id) }
                else if asked == 5 { store.forgetMemory(target, projectID: project.id) }
                return true
            }
            let left = store.projects.first { $0.id == project.id }?.memory ?? []
            check(asked == 5 && !left.contains { $0.id == target.id }, "the note was forgotten at the last check, after four earlier changes")
            check(sent != nil && sent?.selection.text.contains(target.id.uuidString) == false && sent?.selection.manifest.notes.contains(target.id) == false,
                  "a note forgotten at the last check is not in the briefing that is sent")
        }

        // G. The save at the end of a turn fails: it is reported, and nothing is handed on.
        do {
            let folder = root.appendingPathComponent("library-save-fails")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var small = Project(); small.name = "Save fails"; small.participants = ["claude", "codex", "eve"]
            var room = Conversation(); room.projectID = small.id; room.title = "Collaboration"; room.recipient = "claude,codex,eve"
            var saved = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [small], preferences: preferences)
            saved.environment = "staging"
            try JSONEncoder().encode(saved).write(to: folder.appendingPathComponent("workspace.json"))
            let failingEnvironment = WorkspaceEnvironment(staging: true, library: folder)
            let other = ConversationStore(directory: folder, transportFactory: { agent, room in
                let t = FreezeTeammate(agent, room: room); transports[agent + "@" + room] = t; return t
            }, environment: failingEnvironment, workspaceSandbox: failingEnvironment, sqlite: true)
            check(other.storageError == nil && other.persisterOverride != nil, "the second library opens on SQLite")
            if let base = other.persisterOverride {
                let watched = WatchedPersister(base); other.persisterOverride = watched
                await other.start()
                try await wait("second room connects") { !other.connecting && everyone.allSatisfy { other.seats[$0]?.state == "connected" } }
                let key = room.id.uuidString.lowercased()
                func say(_ text: String) { other.conversation.recipient = "claude"; other.conversation.draft = text; other.send() }
                teammate("claude", key)?.reply = { _ in "All good." }
                say("First, a turn that saves.")
                try await wait("the good turn ends") { !other.busy && other.conversation.messages.contains { $0.text.contains("All good.") && $0.state == "completed" } }
                try await wait("the good turn is saved") { watched.landed.last?.workspace.conversations.first { $0.id == room.id }?.messages.contains { $0.text.contains("All good.") && $0.state == "completed" } == true }
                check(other.storageError == nil, "no save problem yet")
                // Claude's reply begins, then the disk fills up before the turn is saved.
                teammate("claude", key)?.reply = { _ in watched.failing = true; return "Unsaved words. @Codex please check this." }
                let before = teammate("codex", key)?.prompts.count ?? 0
                say("Second, a turn whose save fails.")
                try await wait("the failure is reported") { other.storageError != nil }
                try await Task.sleep(for: .milliseconds(800))
                check(watched.failed > 0 && other.storageError?.contains("Sending is paused") == true, "a failed end-of-turn save is reported, and sending is paused")
                check((teammate("codex", key)?.prompts.count ?? 0) == before, "no handoff is sent after a turn that could not be saved")
                check(other.conversation.messages.contains { $0.text.contains("Unsaved words.") }, "the reply that could not be saved is still on screen")
                check(!other.busy, "the room is not left busy")
                other.shutdown()
            }
        }

        // H. Quit right after the chime, while the end-of-turn save is still being written.
        reset()
        check(store.persisterOverride != nil, "the main library saves through SQLite")
        if let base = store.persisterOverride {
            let watched = WatchedPersister(base); store.persisterOverride = watched
            teammate("claude")?.reply = { _ in watched.delay = 0.4; return "Quitgate words." }
            let chimed = chimes.count
            send("One last thing.", to: "claude")
            try await wait("the chime") { chimes.count > chimed }
            func holdsLast() -> Bool {
                watched.landed.last?.workspace.conversations.first { $0.id == team.id }?.messages.contains { $0.text.contains("Quitgate words.") && $0.state == "completed" } == true
            }
            check(!holdsLast(), "the finished turn is not on disk yet at the chime (so this really tests the quit)")
            store.shutdown()
            check(holdsLast() && store.storageError == nil, "quitting right after the chime waits for the save: the finished turn is on disk")
            let revisions = watched.landed.map(\.revision)
            check(revisions == revisions.sorted() && Set(revisions).count == revisions.count, "every save landed in order")
        }
        print(failures == 0 ? "PASS RoundEndFreezeStoreTests" : "FAIL RoundEndFreezeStoreTests: \(failures) failure(s)")
        if failures > 0 { exit(1) }
    }
}
