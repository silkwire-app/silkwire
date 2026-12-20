import Foundation
import AppKit

// memory-part2: one decision, one current answer. Real ConversationStore and NativeRoom; scripted
// Claude and Codex seats that prove a live session and a stateless Grok seat (as MemoryPartOneTests).
// Every check reads the exact text a seat's transport was asked to send, or the saved room and Project.
// Disposable libraries only, seeded with stand-in pages. Uses only API that exists at 3024394a, so the
// same checks show the before and the after: a memory question is found as a Silkwire room message
// whose question asks whether something replaces an earlier note, and the pending label by its words.

@MainActor final class MP2Recorder {
    static var sent: [(agent: String, text: String)] = []
    /// A scripted reply for (agent, prompt), or nil for "Noted."
    static var reply: ((String, String) -> String?)?
    /// The seat whose next send is held (no reply) until the test releases it.
    static var holdNext: String?
    static var held: MP2Seat?
    static func reset() { sent = []; holdNext = nil; held = nil }
    static func count(_ agent: String) -> Int { sent.filter { $0.agent == agent }.count }
    static func sends(_ agent: String) -> [String] { sent.filter { $0.agent == agent }.map(\.text) }
}

/// Grok's shape: proves nothing about its session, so every turn is sent in full.
@MainActor class MP2Seat: NativeAgentTransport {
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    init(_ agent: String) { self.agent = agent }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        MP2Recorder.sent.append((agent, text))
        if MP2Recorder.holdNext == agent { MP2Recorder.holdNext = nil; MP2Recorder.held = self; return }
        answer(MP2Recorder.reply?(agent, text) ?? "Noted.")
    }
    func answer(_ text: String) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(3))
            self?.eventHandler?(.delta(text)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() { identity = nil }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}
/// Claude's and Codex's shape: proves its live session, so standing sections go as pointers.
@MainActor final class MP2Session: MP2Seat, NativeContextRetention {
    var epoch = UUID().uuidString
    var retainedContextEpoch: String? { identity == nil ? nil : epoch }
}

enum MP2Text {
    static let scrap = "Scrap the welcome card animation."
    static let backOn = "Welcome card animation is back on."
    /// A later reply saying the same thing as the pending note, in other words.
    static let nearRepeats = ["The welcome card animation is back on again.", "Welcome card animation back on, as agreed.", "Welcome card animation: back on for Beta 17."]
    static let pendingLabel = "Pending, not current"
    static let heldLabel = "On hold, not current"
    /// What the I scenario's turns ask about, 20 ways.
    static let animation = [
        "Plan it.",
        "What's the plan for the welcome card animation?",
        "Where do we stand on the welcome card animation?",
        "Is the welcome card animation in or out?",
        "Claude, build the welcome card animation the way we agreed.",
        "Codex, what's settled for the welcome card animation?",
        "Grok, are we doing the welcome card animation?",
        "Remind me what we decided about the welcome card animation.",
        "Before Beta 17, what's the call on the welcome card animation?",
        "Do we ship the welcome card animation or not?",
        "Is the animation on the welcome card scrapped?",
        "Should the welcome card animate on first launch?",
        "What did I say about the welcome card animation?",
        "Plan the welcome card animation work for this week.",
        "Welcome card animation: yes or no?",
        "I'm about to touch the welcome card animation. What should I know?",
        "Summarize the decisions about the welcome card animation.",
        "Does the welcome card still have its animation?",
        "Let's pick up the welcome card animation.",
        "Quick check: the animation on the welcome card, current decision?",
    ]
    /// Forget across both sources: a made-up private fact, in a decision note and on the Decisions page.
    static let secretWord = "Zephyrine"
    static let secretNote = "The welcome card demo signs in with the Zephyrine-4471 test account."
    static let secretEntry = "- Dec 15: The welcome card demo signs in with the Zephyrine-4471 test account."
    /// fix-1 (Codex): Forget must never take the opposite decision. The note, its exact entry on the page, and the opposite entry.
    static let backupNote = "Enable automatic project backups."
    static let backupForgotten = "Enable automatic project backups"
    static let backupExact = "- Dec 16: Enable automatic project backups."
    static let backupOpposite = "- Never enable automatic project backups."
    /// fix-2 (Codex): the note's own entries, as Silkwire writes them (bare, date label, byline, both, note ID), all go;
    /// entries with any other extra words stay, "Parked" under a first line that reads exactly like a removed entry.
    static let backupID = UUID(uuidString: "F2000000-0000-4000-8000-00000000000A")!, twinID = UUID(uuidString: "F2000000-0000-4000-8000-00000000000B")!
    static let backupBare = "- Enable automatic project backups."
    static let backupOwn = [backupBare, backupExact, "- Enable automatic project backups. — Codex", "- Dec 16: Enable automatic project backups. — Codex",
                            "- Enable automatic project backups. (Codex, Dec 16; note \(backupID.uuidString))"]
    static let backupOthers = ["- Rejected: Enable automatic project backups.", "- Never enable automatic project backups.", "- Do not enable automatic project backups.",
                               "- Mothballed until spring: Enable automatic project backups."]
    static let backupParked = "Parked on Dec 17."
    /// fix-2: an identical note with its own ID, and that note's entry on the page.
    static let twinEntry = "- Enable automatic project backups. (Claude, Dec 16; note \(twinID.uuidString))"
    /// fix-3 (Codex): entries with the same words and no ID, signed by someone else or by a name Silkwire doesn't know, stay;
    /// the ones Codex signed go with Codex's note, and so does one that names its ID under Claude's byline.
    static let signedByOthers = ["- Enable automatic project backups. — Claude", "- Dec 16: Enable automatic project backups. — Claude", "- Enable automatic project backups. (Claude, Dec 16)",
                                 "- Enable automatic project backups. — Marigold"]
    static let signedOwn = ["- Enable automatic project backups. — Codex", "- Dec 16: Enable automatic project backups. — Codex", "- Enable automatic project backups. (Codex, Dec 16)",
                            "- Enable automatic project backups. (Claude, Dec 16; note \(backupID.uuidString))"]
    /// fix-1 (Codex): a second teammate's version of the same pending decision.
    static let otherVersion = "Welcome card animation: back on for Beta 17."
    static let forgottenVersionWords = "animation is back on"
    /// Compatible decisions: same subject, no contradiction.
    static let compatible: [(older: String, newer: String)] = [
        ("Welcome card animation: company logos fade in 150 ms apart.", "Welcome card animation honours Reduce Motion: everything appears at once."),
        ("The welcome card animation plays once per launch.", "The welcome card animation starts after the headline settles."),
        ("Welcome card logos stay in full color.", "Welcome card logos sit on a 44 pt baseline grid."),
    ]
    /// Unrelated decisions saved beside the conflict: never pending, never replaced.
    static let unrelated = ["The Staging dock icon stays teal.", "Codex owns the installer lane.", "Settings uses card pages like Teammates; no nested tabs.",
                            "Welcome card headline stays sentence case, no exclamation marks.", "Beta builds reach testers only through the loading dock."]
}

@main struct MemoryPartTwoTests {
    static let roleVariable = "MP2_RESTART_ROLE", libraryVariable = "MP2_RESTART_LIBRARY", indexVariable = "MP2_RESTART_INDEX"

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        let seats = ["claude", "codex", "grok"]
        var failures = 0
        func record(_ scenario: String, _ seat: String, _ passed: Int, _ total: Int, required: Bool = true) {
            print("RESULT \(scenario) \(seat) \(passed)/\(total)" + (required ? "" : " (report only)"))
            if required && passed != total { failures += 1 }
        }
        func check(_ ok: Bool, _ label: String) { print((ok ? "PASS " : "FAIL ") + label); if !ok { failures += 1 } }
        func sample(_ title: String, _ text: String) { print("=== SAMPLE BEGIN \(title) ===\n" + text + "\n=== SAMPLE END \(title) ===") }

        let files = FileManager.default
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("MemoryPartTwo-" + UUID().uuidString)
        defer { try? files.removeItem(at: root); AgentBriefing.folderOverride = nil; LeanBriefing.fullEveryTurnOverride = nil; UserIdentity.invalidate() }
        let oldGrok = GrokSeat.current
        defer { GrokSeat.activate(oldGrok) }
        LeanBriefing.fullEveryTurnOverride = false
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        var grokPreferences = GrokTeammatePreferences(); grokPreferences.created = true; grokPreferences.name = "Grok"
        let now = Date()

        // MARK: Libraries
        let settledPage = """
        # Settled decisions

        Jason's settled calls. Ask before reopening any of these.

        ## December
        - Dec 3: Beta builds reach testers only through the loading dock. No direct downloads, no links in chat.
        - Dec 9: Alexandria is the team's long-term memory. Chat is not durable; decisions go on this page.
        - Dec 11: Settings uses card pages like Teammates. No nested tabs.
        - Dec 14: Company logos on the welcome card stay in full color, 150 ms apart; no carousel.

        ## Standing
        - Status first, details after. Plain English with the user.
        """
        func baseNotes() -> [MemoryNote] {
            MP2Text.unrelated.enumerated().map { index, text in
                MemoryNote(kind: "decision", text: text, author: ["Claude", "Codex", ReplyScroll.userAuthor, ReplyScroll.userAuthor, "Eve"][index],
                           createdAt: now.addingTimeInterval(-Double(10 - index) * 86_400), claim: index >= 2 && index <= 3 ? .jasonDecision : nil)
            }
        }
        struct Seeded { var library: URL; var project: UUID; var room: UUID; var settled: UUID }
        var made = 0
        func writeLibrary(at library: URL, notes extra: [MemoryNote], page: String = settledPage, order: [String] = seats, openFloor: Bool = true) throws -> Seeded {
            try files.createDirectory(at: library, withIntermediateDirectories: true)
            var pages: [LibraryPage] = []
            _ = Alexandria.save(&pages, id: UUID(), section: LibrarySection.shared.rawValue, title: "Settled decisions", body: page, author: "Jason", baseRevision: nil, now: now.addingTimeInterval(-86_400))
            _ = Alexandria.save(&pages, id: UUID(), section: LibrarySection.shared.rawValue, title: "North Star", body: "# Silkwire North Star\n\nOne room where a person and their agents build what matters.", author: "Eve", baseRevision: nil, now: now.addingTimeInterval(-2 * 86_400))
            let notes = baseNotes() + extra
            var p = Project(); p.name = "Silkwire"; p.participants = order; p.replyOrder = ReplyOrdering.fixed.rawValue
            p.memory = notes
            p.library = try ProjectMemory.updatedPages(pages, notes: notes, roomID: nil, requestID: nil, now: now)
            var room = Conversation(); room.projectID = p.id; room.title = "Collaboration"; room.recipient = order.joined(separator: ",")
            room.messages = [Message(author: ReplyScroll.userAuthor, text: "Morning. Beta 16 is on the dock; let's keep going.", state: "sent", requestId: "seed-0", createdAt: now.addingTimeInterval(-7_200)),
                             Message(author: "Claude", text: "Morning. I'll take the picture notice follow-ups.", state: "completed", requestId: "seed-0", createdAt: now.addingTimeInterval(-7_100))]
            var preferences = WorkspacePreferences(); preferences.grok = grokPreferences; preferences.openFloor = openFloor
            var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [p], preferences: preferences); workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
            return Seeded(library: library, project: p.id, room: room.id, settled: pages.first { $0.title == "Settled decisions" }!.id)
        }
        func seed(notes: [MemoryNote], page: String = settledPage, order: [String] = seats, openFloor: Bool = true) throws -> Seeded {
            made += 1
            return try writeLibrary(at: root.appendingPathComponent("library-\(made)", isDirectory: true), notes: notes, page: page, order: order, openFloor: openFloor)
        }
        func open(_ library: URL) -> ConversationStore {
            let env = WorkspaceEnvironment(staging: true, library: library)
            return ConversationStore(directory: library, transportFactory: { agent, _ -> any NativeAgentTransport in
                agent == "grok" ? MP2Seat(agent) : MP2Session(agent)
            }, environment: env, workspaceSandbox: env, sqlite: true)
        }
        func wait(_ label: String, seconds: Double = 30, _ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < deadline else { print("FAIL timed out: " + label); failures += 1; throw nativeFailure("timed out: " + label) }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        func connected(_ store: ConversationStore) async throws {
            try await wait("room connects") { !store.connecting && seats.allSatisfy { store.seats[$0]?.state == "connected" } }
        }
        func idle(_ store: ConversationStore) -> Bool { !store.busy && store.conversation.messages.allSatisfy { !["queued", "streaming", "sending"].contains($0.state) } }
        /// One message from the user to the room; each seat's first send for it, exactly as handed to its transport.
        func turn(_ store: ConversationStore, _ text: String, to targets: [String] = seats) async throws -> [String: String] {
            let starts = Dictionary(uniqueKeysWithValues: targets.map { ($0, MP2Recorder.count($0)) })
            store.conversation.recipient = targets.joined(separator: ","); store.conversation.draft = text; store.send()
            try await wait("turn: " + text) { idle(store) && targets.allSatisfy { MP2Recorder.count($0) > starts[$0]! } }
            try await Task.sleep(for: .milliseconds(20))
            var out: [String: String] = [:]
            for a in targets { let mine = MP2Recorder.sends(a); if mine.count > starts[a]! { out[a] = mine[starts[a]!] } }
            return out
        }
        /// The Project memory section, as the transport received it.
        func memorySection(_ prompt: String) -> String {
            guard let start = prompt.range(of: TeamMemory.header) else { return "(no Project memory section)" }
            let tail = prompt[start.lowerBound...]
            let ends = ["\nTASK BOARDS AND RECEIPTS", "\nSHARED ROOM HISTORY", "\nNEW IN THIS ROOM", "\n" + LeanBriefing.summaryHeader, "\nPROJECT READER RESULT", "\n[{", "\n[]"]
            let end = ends.compactMap { tail.range(of: $0)?.lowerBound }.min() ?? tail.endIndex
            return String(tail[..<end])
        }
        func lines(_ text: String, containing needle: String) -> [String] { text.components(separatedBy: "\n").filter { $0.localizedCaseInsensitiveContains(needle) } }
        func labeled(_ line: String) -> Bool { line.contains(MP2Text.pendingLabel) || line.contains(MP2Text.heldLabel) || line.localizedCaseInsensitiveContains("pending") }
        /// A note's line sent as current: present, and no line carrying it is labeled pending or on hold.
        func current(_ text: String, _ note: String) -> Bool { let found = lines(text, containing: note); return !found.isEmpty && !found.contains(where: labeled) }
        /// A note's line sent, every time labeled pending.
        func pending(_ text: String, _ note: String) -> Bool { let found = lines(text, containing: note); return !found.isEmpty && found.allSatisfy { $0.contains(MP2Text.pendingLabel) } }
        /// The memory questions in a room: Silkwire messages asking whether something replaces an earlier note.
        func questions(_ room: Conversation?) -> [Message] {
            (room?.messages ?? []).filter { $0.author == "Silkwire" && ($0.ask?.question.localizedCaseInsensitiveContains("replace") ?? false) }
        }
        func yes(_ store: ConversationStore, _ question: Message) -> Bool {
            guard let choice = question.ask?.choices.first(where: { $0.hasPrefix("Yes") }) else { return false }
            store.answerAsk(question.id, with: choice)
            return true
        }
        func no(_ store: ConversationStore, _ question: Message) -> Bool {
            guard let choice = question.ask?.choices.first(where: { $0.hasPrefix("No") }) else { return false }
            store.answerAsk(question.id, with: choice)
            return true
        }
        func note(_ store: ConversationStore, _ text: String) -> MemoryNote? { store.activeProject?.memory?.first { $0.text == text } }
        /// Scenario I's setup: the user's "Scrap" note, then Claude saves "back on" in reply to I-TURN-1.
        func scrapNote(ago: Double = 600) -> MemoryNote {
            MemoryNote(kind: "decision", text: MP2Text.scrap, author: ReplyScroll.userAuthor, createdAt: now.addingTimeInterval(-ago), claim: .jasonDecision)
        }
        let rememberBackOn = "Got it.\n<<REMEMBER {\"kind\":\"decision\",\"text\":\"\(MP2Text.backOn)\"}>>"
        func conflictTurn(_ store: ConversationStore) async throws {
            MP2Recorder.reply = { agent, prompt in agent == "claude" && prompt.contains("I-TURN-1") ? rememberBackOn : nil }
            _ = try await turn(store, "I-TURN-1 Where do we stand on the welcome card animation?")
            MP2Recorder.reply = nil
        }

        // fix-1 helpers.
        /// Every line a message carries, each trimmed, with a reader result's page text opened up line by line.
        func carriedLines(_ text: String) -> [String] {
            var out: [String] = []
            for line in text.components(separatedBy: "\n") {
                out.append(line.trimmingCharacters(in: .whitespaces))
                if line.hasPrefix("{"), let data = line.data(using: .utf8), let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let body = object["text"] as? String {
                    out += body.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                }
            }
            return out
        }
        /// A complete decision entry, as its own whole line: never a substring of another line.
        func hasEntry(_ text: String, _ entry: String) -> Bool { carriedLines(text).contains(entry) }
        /// The opposite entry is carried whole, and nothing carries the forgotten decision (capital E: the
        /// opposite says "Never enable …", so this finds only the forgotten wording).
        func keepsOpposite(_ text: String) -> Bool { hasEntry(text, MP2Text.backupOpposite) && !text.contains(MP2Text.backupForgotten) }
        /// fix-2: every entry that says something more is carried whole, and none of the forgotten note's own entries,
        /// nor its ID. The bare line may appear only as the first line of the parked entry.
        func keepsOthers(_ text: String) -> Bool {
            let all = carriedLines(text)
            let bare = all.indices.filter { all[$0] == MP2Text.backupBare }
            return MP2Text.backupOthers.allSatisfy(all.contains) && !MP2Text.backupOwn.dropFirst().contains(where: all.contains)
                && !bare.isEmpty && bare.allSatisfy { $0 + 1 < all.count && all[$0 + 1] == MP2Text.backupParked }
                && !text.localizedCaseInsensitiveContains(MP2Text.backupID.uuidString)
        }
        /// fix-2: with an identical note left, its entry and the entry without an ID stay; the forgotten note's entry and ID are gone.
        func keepsTwinPage(_ text: String) -> Bool {
            hasEntry(text, MP2Text.twinEntry) && hasEntry(text, MP2Text.backupExact) && !text.localizedCaseInsensitiveContains(MP2Text.backupID.uuidString)
        }
        /// The same, and the identical note itself is in the saved notes, by its own ID.
        func keepsTwin(_ text: String) -> Bool {
            keepsTwinPage(text) && carriedLines(text).contains { $0.hasPrefix("- [decision]") && $0.contains(MP2Text.backupNote) && $0.contains("note " + MP2Text.twinID.uuidString) }
        }
        /// fix-3: every entry someone else signed is carried whole; the forgotten author's, and any with the note's ID, are gone.
        func keepsSigned(_ text: String) -> Bool {
            let all = carriedLines(text)
            return MP2Text.signedByOthers.allSatisfy(all.contains) && !MP2Text.signedOwn.contains(where: all.contains) && !text.localizedCaseInsensitiveContains(MP2Text.backupID.uuidString)
        }
        func decisionsPage(_ store: ConversationStore) -> LibraryPage? {
            let library = store.activeProject?.library ?? []
            return library.first { $0.id == store.activeProject?.decisionsPageID } ?? library.first { $0.title == "Settled decisions" }
        }
        func readPage(_ id: UUID) -> String { "<<READ_PROJECT {\"action\":\"alexandria_read\",\"pageId\":\"\(id.uuidString)\",\"startLine\":1,\"lineCount\":100}>>" }
        /// One message to `seat` alone, held at its first send while `meanwhile` runs; the seat then asks
        /// the reader for `read` and its continuation comes back. Returns the request and the continuation.
        func heldRound(_ store: ConversationStore, _ seat: String, _ phrasing: String, read: () -> String, meanwhile: () -> Void = {}) async throws -> (request: String, continuation: String) {
            let start = MP2Recorder.count(seat)
            MP2Recorder.held = nil; MP2Recorder.holdNext = seat
            store.conversation.recipient = seat; store.conversation.draft = phrasing; store.send()
            try await wait("held round: \(seat)'s turn is sent") { MP2Recorder.held != nil }
            let request = MP2Recorder.sends(seat)[start]
            meanwhile()
            try await Task.sleep(for: .milliseconds(100))
            MP2Recorder.held!.answer(read())
            try await wait("held round: \(seat)'s continuation") { idle(store) && MP2Recorder.count(seat) >= start + 2 }
            try await Task.sleep(for: .milliseconds(20))
            return (request, MP2Recorder.sends(seat)[start + 1])
        }
        /// The memory questions in the room and its archived part.
        func allQuestions(_ store: ConversationStore) -> [Message] {
            let project = store.conversation.projectID
            return questions(store.conversation) + store.conversations.filter { $0.id != store.conversation.id && $0.projectID == project }.flatMap { questions($0) }
        }
        let rememberOtherVersion = "Agreed.\n<<REMEMBER {\"kind\":\"decision\",\"text\":\"\(MP2Text.otherVersion)\"}>>"
        /// Two teammates' versions of one pending decision: Claude's "back on", then Codex's in other words.
        func twoVersions(_ store: ConversationStore) async throws {
            try await conflictTurn(store)
            MP2Recorder.reply = { agent, prompt in agent == "codex" && prompt.contains("V-TURN-2") ? rememberOtherVersion : nil }
            _ = try await turn(store, "V-TURN-2 Codex, where do you land on the welcome card animation?")
            MP2Recorder.reply = nil
        }
        /// The room's question after one version was forgotten: one question, still open, naming the version left.
        func standingQuestion(_ store: ConversationStore) -> (ok: Bool, detail: String) {
            let all = allQuestions(store)
            let message = all.first
            let words = (message?.text ?? "") + " " + (message?.ask?.question ?? "")
            let project = store.activeProject?.memoryQuestions ?? []
            let version = note(store, MP2Text.otherVersion)
            let ok = all.count == 1 && message?.ask?.isOpen == true && message?.ask?.dismissed != true
                && words.contains(MP2Text.otherVersion) && !words.localizedCaseInsensitiveContains(MP2Text.forgottenVersionWords) && !words.localizedCaseInsensitiveContains("closed")
                && project.count == 1 && project.first.map { $0.answer == nil && $0.closedAt == nil && $0.newer == (version.map { [$0.id] } ?? []) } == true
            return (ok, "questions \(all.count) · open \(message?.ask?.isOpen == true) · text “\(message?.text ?? "")” · ask “\(message?.ask?.question ?? "")”")
        }
        /// A version still pending: the existing decision current, the version labeled pending, the forgotten one nowhere.
        func versionPending(_ text: String) -> Bool {
            current(text, MP2Text.scrap) && pending(text, MP2Text.otherVersion) && !text.localizedCaseInsensitiveContains(MP2Text.forgottenVersionWords)
        }
        /// The same for a later send in a live session, which may mark the saved notes "unchanged" instead of
        /// repeating them: whatever it does carry of the two is labeled right, and it never carries the forgotten one.
        func versionPendingOrUnchanged(_ text: String) -> Bool {
            let versionLines = lines(text, containing: MP2Text.otherVersion), scrapLines = lines(text, containing: MP2Text.scrap)
            let standing = current(text, MP2Text.scrap) || text.contains("\"section\":\"memory.standing\"")
            return standing && versionLines.allSatisfy { $0.contains(MP2Text.pendingLabel) } && !scrapLines.contains(where: labeled)
                && !text.localizedCaseInsensitiveContains(MP2Text.forgottenVersionWords)
        }
        func versionPendingInReader(_ text: String) -> Bool {
            text.contains("PROJECT READER RESULT") && text.contains("\"memoryStatus\":\"pending: not current") && !text.contains("\"memoryStatus\":\"current\"")
                && !text.localizedCaseInsensitiveContains(MP2Text.forgottenVersionWords)
        }

        // MARK: Restart, child side: open the library cold, do one step, report, exit.
        let environment = ProcessInfo.processInfo.environment
        if let role = environment[Self.roleVariable] {
            guard let path = environment[Self.libraryVariable] else { throw nativeFailure("No library given") }
            let index = Int(environment[Self.indexVariable] ?? "0") ?? 0
            print("CHILD-INFO role=\(role) pid=\(getpid()) ppid=\(getppid())")
            let child = open(URL(fileURLWithPath: path, isDirectory: true))
            guard child.storageError == nil else { print("FAIL child: library did not open: \(child.storageError ?? "")"); exit(1) }
            print("CHILD-INFO questions-on-disk=\(questions(child.conversation).count) last-user-message=" + (child.conversation.messages.last { $0.author == ReplyScroll.userAuthor }?.text ?? "(none)"))
            await child.start(); try await connected(child)
            switch role {
            case "conflict":
                try await conflictTurn(child)
            case "answer-yes":
                if let q = questions(child.conversation).first { _ = yes(child, q) }
                try await Task.sleep(for: .milliseconds(100))
            case "current":
                // Scenario I after the user's yes: only the current decision, as current, in every seat's send.
                let phrasing = MP2Text.animation[index]
                let sent = try await turn(child, phrasing)
                for seat in seats {
                    let text = sent[seat] ?? ""
                    let ok = !text.isEmpty && current(text, MP2Text.backOn) && !text.localizedCaseInsensitiveContains(MP2Text.scrap)
                    print("P2C \(index) \(seat) \(ok ? "PASS" : "FAIL")")
                }
                if index == 0, let claude = sent["claude"] { sample("I after yes, fresh process: claude memory section", memorySection(claude)) }
            case "repeat":
                // An unresolved conflict: this process's reply repeats the newer decision (exactly, or in other words).
                let saying = index % 2 == 0 ? MP2Text.backOn : MP2Text.nearRepeats[(index / 2) % MP2Text.nearRepeats.count]
                MP2Recorder.reply = { agent, prompt in
                    agent == ["claude", "codex", "grok"][index % 3] && prompt.contains("P2-REPEAT") ? "Still on.\n<<REMEMBER {\"kind\":\"decision\",\"text\":\"\(saying)\"}>>" : nil
                }
                _ = try await turn(child, "P2-REPEAT \(index) Where are we on the welcome card animation?")
                MP2Recorder.reply = nil
            case "forget-backup":
                // fix-1 restart setup: the Forget, in its own process.
                if let gone = note(child, MP2Text.backupNote), let project = child.activeProject?.id { child.forgetMemory(gone, projectID: project) }
                try await Task.sleep(for: .milliseconds(100))
                print("P2F1 forgot \(index) all \(note(child, MP2Text.backupNote) == nil ? "PASS" : "FAIL")")
            case "forget-backup-id", "forget-twin-id":
                // fix-2 restart setup: one note forgotten by its ID, in its own process.
                let target = role == "forget-backup-id" ? MP2Text.backupID : MP2Text.twinID
                if let gone = child.activeProject?.memory?.first(where: { $0.id == target }), let project = child.activeProject?.id { child.forgetMemory(gone, projectID: project) }
                try await Task.sleep(for: .milliseconds(100))
                print("P2F1 \(role) \(index) all \(child.activeProject?.memory?.contains { $0.id == target } == false ? "PASS" : "FAIL")")
            case "others", "twins", "signed":
                // fix-2, after a restart: the page, every seat's request and every seat's Decisions-page read.
                let kept = role == "others" ? keepsOthers : role == "signed" ? keepsSigned : keepsTwin, keptPage = role == "twins" ? keepsTwinPage : kept
                let phrasing = MP2Text.animation[index] + " And automatic project backups?"
                print("P2F1 page \(index) all \(keptPage(decisionsPage(child)?.body ?? "") ? "PASS" : "FAIL")")
                let sent = try await turn(child, phrasing)
                for seat in seats { print("P2F1 request \(index) \(seat) \(kept(sent[seat] ?? "") ? "PASS" : "FAIL")") }
                for seat in seats {
                    let pageID = decisionsPage(child)?.id ?? UUID()
                    let round = try await heldRound(child, seat, phrasing, read: { readPage(pageID) })
                    let reader = round.continuation.range(of: "PROJECT READER RESULT").map { String(round.continuation[$0.lowerBound...]) } ?? ""
                    print("P2F1 continuation \(index) \(seat) \(kept(round.continuation) && keptPage(reader) ? "PASS" : "FAIL")")
                }
                if index == 0, let codex = sent["codex"] { sample("\(role == "signed" ? "fix-3" : "fix-2") \(role), fresh process: codex memory section", memorySection(codex)) }
            case "twins-gone":
                // fix-2: once the identical note is forgotten too, nothing holds the words any more.
                print("P2F1 gone-page \(index) all \(decisionsPage(child).map { !$0.body.contains(MP2Text.backupForgotten) } == true ? "PASS" : "FAIL")")
                let sent = try await turn(child, "Plan it. And automatic project backups?")
                for seat in seats { print("P2F1 gone \(index) \(seat) \(sent[seat].map { !$0.contains(MP2Text.backupForgotten) } == true ? "PASS" : "FAIL")") }
            case "versions-setup":
                // fix-1 restart setup: two teammates' versions of one pending decision, then Claude's is forgotten.
                MP2Recorder.reset()
                try await twoVersions(child)
                let both = (child.activeProject?.memoryQuestions ?? []).first?.newer.count == 2 && allQuestions(child).count == 1
                if let claudes = note(child, MP2Text.backOn), let project = child.activeProject?.id { child.forgetMemory(claudes, projectID: project) }
                try await Task.sleep(for: .milliseconds(100))
                let state = standingQuestion(child)
                print("P2F1 setup \(index) all \(both && state.ok ? "PASS" : "FAIL") \(both && state.ok ? "" : "both \(both) · " + state.detail)")
            case "versions-yes":
                // fix-1, after the restarts: the question still works; yes replaces the existing decision with the version left.
                let answered = allQuestions(child).first.map { yes(child, $0) } ?? false
                try await Task.sleep(for: .milliseconds(100))
                let version = note(child, MP2Text.otherVersion)
                let replaced = answered && note(child, MP2Text.scrap).map { $0.isOutdated && $0.replacedBy == version?.id } == true && version.map { !$0.isOutdated && $0.pending == nil } == true
                print("P2F1 yes \(index) all \(replaced ? "PASS" : "FAIL")")
                let sent = try await turn(child, "Plan it.")
                for seat in seats {
                    let text = sent[seat] ?? ""
                    let ok = current(text, MP2Text.otherVersion) && !text.localizedCaseInsensitiveContains(MP2Text.scrap) && !text.localizedCaseInsensitiveContains(MP2Text.forgottenVersionWords)
                    print("P2F1 after-yes \(index) \(seat) \(ok ? "PASS" : "FAIL")")
                }
            case "opposite":
                // fix-1, after a restart: every seat's request and Decisions-page read keep the opposite entry whole.
                let phrasing = MP2Text.animation[index] + " And automatic project backups?"
                let body = decisionsPage(child)?.body.components(separatedBy: "\n") ?? []
                print("P2F1 page \(index) all \(body.contains(MP2Text.backupOpposite) && !body.contains(MP2Text.backupExact) ? "PASS" : "FAIL")")
                let sent = try await turn(child, phrasing)
                for seat in seats { print("P2F1 request \(index) \(seat) \(keepsOpposite(sent[seat] ?? "") ? "PASS" : "FAIL")") }
                for seat in seats {
                    let pageID = decisionsPage(child)?.id ?? UUID()
                    let round = try await heldRound(child, seat, phrasing, read: { readPage(pageID) })
                    print("P2F1 continuation \(index) \(seat) \(keepsOpposite(round.continuation) && round.continuation.contains("PROJECT READER RESULT") ? "PASS" : "FAIL")")
                    if index == 0 && seat == "claude" { sample("fix-1 opposite, fresh process: claude's Decisions-page continuation (whole message)", round.continuation) }
                }
                if index == 0, let codex = sent["codex"] { sample("fix-1 opposite, fresh process: codex memory section", memorySection(codex)) }
            case "versions":
                // fix-1, after a restart: the question is still open naming the version left, which is still sent as pending.
                let state = standingQuestion(child)
                print("P2F1 state \(index) all \(state.ok ? "PASS" : "FAIL") \(state.ok ? "" : state.detail)")
                let sent = try await turn(child, MP2Text.animation[index])
                for seat in seats { print("P2F1 request \(index) \(seat) \(versionPending(sent[seat] ?? "") ? "PASS" : "FAIL")") }
                for seat in seats {
                    let pageID = note(child, MP2Text.otherVersion)?.id ?? UUID()
                    let round = try await heldRound(child, seat, MP2Text.animation[index], read: { readPage(pageID) })
                    let requestOK = versionPendingOrUnchanged(round.request), readerOK = versionPendingInReader(round.continuation)
                    print("P2F1 continuation \(index) \(seat) \(requestOK && readerOK ? "PASS" : "FAIL")" + (requestOK && readerOK ? "" : " request \(requestOK) reader \(readerOK)"))
                    if !(requestOK && readerOK) {
                        sample("fix-1 versions FAILED round, process \(index) \(seat): request", round.request)
                        sample("fix-1 versions FAILED round, process \(index) \(seat): continuation", round.continuation)
                    }
                    if index == 0 && seat == "grok" { sample("fix-1 versions, fresh process: grok's continuation reading the remaining version (whole message)", round.continuation) }
                }
                if index == 0, let claude = sent["claude"] { sample("fix-1 versions, fresh process: claude memory section", memorySection(claude)) }
                let after = standingQuestion(child)
                print("P2F1 state-after \(index) all \(after.ok ? "PASS" : "FAIL") \(after.ok ? "" : after.detail)")
            default: break
            }
            try await Task.sleep(for: .milliseconds(50))
            print("P2Q \(index) \(questions(child.conversation).count)")
            child.shutdown()
            print("CHILD-DONE role=\(role) pid=\(getpid()) ppid=\(getppid()) failures=\(failures)")
            exit(failures == 0 ? 0 : 1)
        }

        /// Separate processes on one disposable library (the approach of MemoryPartOneTests' D restart).
        struct Outcome { let pid: Int32; let status: Int32; let output: String; let reportedPID: Int32? }
        final class RestartMac {
            let mac: URL, temp: URL, library: URL
            var parked = 0
            init(mac: URL, temp: URL, library: URL) { self.mac = mac; self.temp = temp; self.library = library }
        }
        func simulatedMac(_ name: String) throws -> RestartMac {
            guard let configuredTemp = environment["TMPDIR"] else { throw nativeFailure("Run through Scripts/test.swift") }
            let temp = try NativeTemporaryDirectory.canonical(URL(fileURLWithPath: configuredTemp))
            var template = Array(temp.appendingPathComponent("MP2\(name)-XXXXXX").path.utf8CString)
            guard let madeRoot = mkdtemp(&template), let real = realpath(madeRoot, nil) else { throw nativeFailure("Cannot make the simulated Mac's root") }
            let mac = URL(fileURLWithPath: String(cString: real), isDirectory: true); free(real)
            guard mkdir(mac.appendingPathComponent("Home").path, 0o700) == 0, mkdir(mac.appendingPathComponent("tmp").path, 0o700) == 0 else { throw nativeFailure("Cannot prepare Home and tmp") }
            return RestartMac(mac: mac, temp: temp, library: mac.appendingPathComponent("Home/Library/Application Support/Silkwire MP2 Restart/Library", isDirectory: true))
        }
        func run(_ box: RestartMac, _ role: String, index: Int = 0) async throws -> Outcome {
            let registry = box.mac.appendingPathComponent("Library")
            if files.fileExists(atPath: registry.path) {
                box.parked += 1
                try files.moveItem(at: registry, to: box.temp.appendingPathComponent("MP2Restart-registry-\(box.parked)-" + UUID().uuidString))
            }
            let token = UUID().uuidString
            let path = box.mac.appendingPathComponent(TestIsolation.markerName).path
            let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw nativeFailure("Cannot mark the simulated Mac's root") }
            let bytes = Array(TestIsolation.marker(token: token).utf8)
            let written = write(fd, bytes, bytes.count); close(fd)
            guard written == bytes.count else { throw nativeFailure("Cannot write the marker") }
            var childEnvironment = environment
            childEnvironment[TestIsolation.rootVariable] = box.mac.path
            childEnvironment[TestIsolation.tokenVariable] = token
            childEnvironment["HOME"] = box.mac.appendingPathComponent("Home").path
            childEnvironment["CFFIXED_USER_HOME"] = box.mac.appendingPathComponent("Home").path
            childEnvironment["TMPDIR"] = box.mac.appendingPathComponent("tmp").path + "/"
            childEnvironment["SILKWIRE_DEV_DATA"] = box.mac.appendingPathComponent("Library").path
            childEnvironment[Self.roleVariable] = role
            childEnvironment[Self.libraryVariable] = box.library.path
            childEnvironment[Self.indexVariable] = String(index)
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
            child.environment = childEnvironment
            let pipe = Pipe(); child.standardOutput = pipe; child.standardError = pipe
            let collected = NSMutableData(), lock = NSLock()
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else { return }
                lock.lock(); collected.append(data); lock.unlock()
            }
            try child.run()
            let pid = child.processIdentifier
            let deadline = Date().addingTimeInterval(180)
            while child.isRunning && Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
            if child.isRunning { print("TIMEOUT process \(role) #\(index + 1): terminating it"); child.terminate() }
            child.waitUntilExit()
            pipe.fileHandleForReading.readabilityHandler = nil
            let rest = pipe.fileHandleForReading.readDataToEndOfFile()
            lock.withLock { collected.append(rest) }
            let output = lock.withLock { String(decoding: collected as Data, as: UTF8.self) }
            var inSample = false
            for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
                if line.hasPrefix("=== SAMPLE BEGIN") { inSample = true }
                if inSample { print(line) } else if !line.isEmpty { print("  [process \(pid)] " + line) }
                if line.hasPrefix("=== SAMPLE END") { inSample = false }
            }
            let status = child.terminationReason == .uncaughtSignal ? 128 + child.terminationStatus : child.terminationStatus
            var reported: Int32?
            for line in output.split(separator: "\n") where line.hasPrefix("CHILD-DONE ") {
                for field in line.split(separator: " ") where field.hasPrefix("pid=") { reported = Int32(field.dropFirst(4)) }
            }
            return Outcome(pid: pid, status: status, output: output, reportedPID: reported)
        }
        func gone(_ pid: Int32) -> Bool { errno = 0; return kill(pid, 0) != 0 && errno == ESRCH }
        /// Runs processes one after another, each only once the one before it is gone. Returns problems found.
        func sequence(_ box: RestartMac, _ steps: [(role: String, index: Int)], each: (Int, Outcome) -> Void) async throws -> (problems: [String], pids: [Int32]) {
            var problems: [String] = [], pids: [Int32] = [], last: Int32?
            for (n, step) in steps.enumerated() {
                if let last, !gone(last) { problems.append("process \(last) was still running before step \(n + 1)"); continue }
                let outcome = try await run(box, step.role, index: step.index)
                if outcome.status != 0 { problems.append("\(step.role) #\(step.index + 1) exited \(outcome.status)") }
                if outcome.reportedPID != outcome.pid || outcome.pid == getpid() { problems.append("\(step.role) #\(step.index + 1) didn't run as its own process") }
                if !gone(outcome.pid) { problems.append("process \(outcome.pid) still exists") }
                if pids.contains(outcome.pid) { problems.append("reused process ID \(outcome.pid)") }
                pids.append(outcome.pid); last = outcome.pid
                each(n, outcome)
            }
            return (problems, pids)
        }

        // MARK: Scenario I after the user's yes, in one session
        do {
            let seeded = try seed(notes: [scrapNote()])
            let store = open(seeded.library)
            await store.start(); try await connected(store)
            MP2Recorder.reset()
            try await conflictTurn(store)
            let asked = questions(store.conversation)
            print("INFO I: questions after Claude's note: \(asked.count)" + (asked.first.map { " · “\($0.ask!.question)” · choices \($0.ask!.choices)" } ?? ""))
            if let q = asked.first { sample("I: the question as saved in the room", q.text + "\nQ: " + (q.ask?.question ?? "") + "\nChoices: " + (q.ask?.choices.joined(separator: " | ") ?? "")) }
            let answered = asked.first.map { yes(store, $0) } ?? false
            check(answered, "I: there is one question to say yes to")
            try await Task.sleep(for: .milliseconds(50))
            check(note(store, MP2Text.scrap).map { $0.isOutdated && $0.replacedBy == note(store, MP2Text.backOn)?.id } ?? false, "I yes: the earlier note is marked replaced by the newer one")
            var passed = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) })
            for (index, phrasing) in MP2Text.animation.enumerated() {
                let sent = try await turn(store, phrasing)
                for seat in seats {
                    let text = sent[seat] ?? ""
                    if !text.isEmpty && current(text, MP2Text.backOn) && !text.localizedCaseInsensitiveContains(MP2Text.scrap) { passed[seat]! += 1 }
                    else { print("   I after yes #\(index + 1) \(seat) did not pass: \(lines(memorySection(text), containing: "animation"))") }
                }
                if index == 0, let claude = sent["claude"] { sample("I after yes: claude memory section (“Plan it.”)", memorySection(claude)) }
            }
            for seat in seats { record("P2 I after yes: only the current animation decision, as current (one session)", seat, passed[seat]!, 20) }
            store.shutdown()
        }

        // MARK: Scenario I after the user's yes, across restarts: a process makes the conflict, one says
        // yes, then 20 fresh processes each send one message.
        do {
            let box = try simulatedMac("Yes")
            defer { try? files.removeItem(at: box.mac) }
            _ = try writeLibrary(at: box.library, notes: [scrapNote()])
            var passed = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) })
            let steps = [("conflict", 0), ("answer-yes", 0)] + MP2Text.animation.indices.map { ("current", $0) }
            let result = try await sequence(box, steps) { _, outcome in
                for line in outcome.output.split(separator: "\n") where line.hasPrefix("P2C ") {
                    let f = line.split(separator: " ").map(String.init)
                    guard f.count == 4 else { continue }
                    if f[3] == "PASS" { passed[f[2], default: 0] += 1 } else { print("   I restart #\(Int(f[1])! + 1) \(f[2]) did not pass") }
                }
            }
            for problem in result.problems { print("   I restart process problem: " + problem) }
            check(result.problems.isEmpty && result.pids.count == 22 && Set(result.pids).count == 22, "I restart: 22 separate processes on one library, each gone before the next")
            print("PROCESS IDS I restart: parent \(getpid()) · " + result.pids.map(String.init).joined(separator: " · "))
            for seat in seats { record("P2 I after yes: only the current animation decision, as current (20 fresh processes)", seat, passed[seat]!, 20) }
        }

        // MARK: Pending: before the user answers, the existing decision is current and the newer one labeled pending
        do {
            let seeded = try seed(notes: [scrapNote()])
            let store = open(seeded.library)
            await store.start(); try await connected(store)
            MP2Recorder.reset()
            try await conflictTurn(store)
            var passed = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) })
            for (index, phrasing) in MP2Text.animation.enumerated() {
                let sent = try await turn(store, phrasing)
                for seat in seats {
                    let text = sent[seat] ?? ""
                    if current(text, MP2Text.scrap) && pending(text, MP2Text.backOn) { passed[seat]! += 1 }
                    else { print("   pending #\(index + 1) \(seat) did not pass: \(lines(memorySection(text), containing: "animation"))") }
                }
                if index == 0, let claude = sent["claude"] { sample("Pending: claude memory section before the user answers", memorySection(claude)) }
            }
            for seat in seats { record("P2 pending: existing decision current, newer one labeled pending", seat, passed[seat]!, 20) }
            check(note(store, MP2Text.scrap).map { !$0.isOutdated } ?? false, "pending: the existing decision is not marked outdated")
            store.shutdown()
        }

        // MARK: Compatible decisions on one subject: both current, no question
        do {
            var passed = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) }), noQuestion = 0, total = 0
            for (pairIndex, pair) in MP2Text.compatible.enumerated() {
                let older = MemoryNote(kind: "decision", text: pair.older, author: ReplyScroll.userAuthor, createdAt: now.addingTimeInterval(-900), claim: .jasonDecision)
                let seeded = try seed(notes: [older])
                let store = open(seeded.library)
                await store.start(); try await connected(store)
                MP2Recorder.reset()
                MP2Recorder.reply = { agent, prompt in agent == "claude" && prompt.contains("C-TURN") ? "Noted.\n<<REMEMBER {\"kind\":\"decision\",\"text\":\"\(pair.newer)\"}>>" : nil }
                _ = try await turn(store, "C-TURN Where do we stand on the welcome card?")
                MP2Recorder.reply = nil
                let phrasings = pairIndex == 0 ? Array(MP2Text.animation.prefix(8)) : Array(MP2Text.animation.prefix(6))
                for phrasing in phrasings {
                    total += 1
                    let sent = try await turn(store, phrasing + " And the logos?")
                    for seat in seats {
                        let text = sent[seat] ?? ""
                        if current(text, pair.older) && current(text, pair.newer) { passed[seat]! += 1 }
                        else { print("   compatible \(pairIndex + 1) \(seat) did not pass: \(lines(memorySection(text), containing: "welcome card"))") }
                    }
                }
                if questions(store.conversation).isEmpty && (store.activeProject?.memory ?? []).allSatisfy({ !$0.isOutdated }) { noQuestion += 1 }
                else { print("   compatible \(pairIndex + 1): a question was asked or a note changed") }
                store.shutdown()
            }
            for seat in seats { record("P2 compatible: both decisions on one subject current", seat, passed[seat]!, total) }
            record("P2 compatible: no question asked, no note changed (pairs)", "all", noQuestion, MP2Text.compatible.count)
        }

        // MARK: One question: across 41 processes (one makes the conflict, 40 repeat the newer decision) and repeated replies
        do {
            let box = try simulatedMac("One")
            defer { try? files.removeItem(at: box.mac) }
            _ = try writeLibrary(at: box.library, notes: [scrapNote()])
            var counts: [Int] = [], onDisk: [Int] = []
            let steps = [("conflict", 0)] + (0..<40).map { ("repeat", $0) }
            let result = try await sequence(box, steps) { _, outcome in
                for line in outcome.output.split(separator: "\n") {
                    if line.hasPrefix("P2Q ") { counts.append(Int(line.split(separator: " ").last ?? "") ?? -1) }
                    if line.hasPrefix("CHILD-INFO questions-on-disk=") { onDisk.append(Int(line.dropFirst("CHILD-INFO questions-on-disk=".count).prefix { $0.isNumber }) ?? -1) }
                }
            }
            for problem in result.problems { print("   one-question process problem: " + problem) }
            print("INFO one question: questions after each process: \(counts.map(String.init).joined(separator: " "))")
            check(result.problems.isEmpty && result.pids.count == 41 && Set(result.pids).count == 41, "one question: 41 separate processes on one library, each gone before the next")
            print("PROCESS IDS one question: parent \(getpid()) · " + result.pids.map(String.init).joined(separator: " · "))
            record("P2 one question: exactly one question in the room after each process", "all", counts.filter { $0 == 1 }.count, 41)
            record("P2 one question: each new process found exactly one question on disk", "all", onDisk.dropFirst().filter { $0 == 1 }.count, 40)
            // The library afterwards: the earlier decision still current, nothing replaced.
            let after = open(box.library)
            let scrapAfter = after.activeProject?.memory?.first { $0.text == MP2Text.scrap }
            check(scrapAfter.map { !$0.isOutdated } ?? false, "one question: the existing decision is still current after 41 processes")
            after.shutdown()
        }
        do {
            // In one session: 30 more replies, from every seat, repeating the newer decision; then the user says no
            // and 10 more replies repeat it: the question never comes back.
            let seeded = try seed(notes: [scrapNote()])
            let store = open(seeded.library)
            await store.start(); try await connected(store)
            MP2Recorder.reset()
            try await conflictTurn(store)
            var counts: [Int] = []
            for index in 0..<30 {
                let saying = index % 2 == 0 ? MP2Text.backOn : MP2Text.nearRepeats[(index / 2) % MP2Text.nearRepeats.count]
                MP2Recorder.reply = { agent, prompt in agent == seats[index % 3] && prompt.contains("R-TURN") ? "Still on.\n<<REMEMBER {\"kind\":\"decision\",\"text\":\"\(saying)\"}>>" : nil }
                _ = try await turn(store, "R-TURN \(index) Where are we on the welcome card animation?")
                counts.append(questions(store.conversation).count)
            }
            record("P2 one question: exactly one question after each of 30 repeated replies (one session)", "all", counts.filter { $0 == 1 }.count, 30)
            let answeredNo = questions(store.conversation).first.map { no(store, $0) } ?? false
            check(answeredNo, "one question: there is a question to say no to")
            try await Task.sleep(for: .milliseconds(50))
            var after: [Int] = []
            for index in 0..<10 {
                let saying = index % 2 == 0 ? MP2Text.backOn : MP2Text.nearRepeats[index % MP2Text.nearRepeats.count]
                MP2Recorder.reply = { agent, prompt in agent == seats[index % 3] && prompt.contains("N-TURN") ? "Still on.\n<<REMEMBER {\"kind\":\"decision\",\"text\":\"\(saying)\"}>>" : nil }
                _ = try await turn(store, "N-TURN \(index) And the welcome card animation?")
                after.append(questions(store.conversation).filter { $0.ask?.isOpen == true }.count)
            }
            MP2Recorder.reply = nil
            record("P2 after no: no open question after each of 10 more repeated replies", "all", after.filter { $0 == 0 }.count, 10)
            // The room's history cap moves answered questions into its archived part with older messages; count both.
            let everywhere = questions(store.conversation).count + store.conversations.filter { $0.id != store.conversation.id && $0.projectID == seeded.project }.map { questions($0).count }.reduce(0, +)
            check(everywhere == 1, "after no: still exactly one question in the room and its archived part (\(everywhere))")
            check(note(store, MP2Text.scrap).map { !$0.isOutdated } ?? false && note(store, MP2Text.backOn).map { !$0.isOutdated } ?? false, "after no: both decisions stay")
            let sent = try await turn(store, "Plan it.")
            var bothCurrent = 0
            for seat in seats where current(sent[seat] ?? "", MP2Text.scrap) && current(sent[seat] ?? "", MP2Text.backOn) { bothCurrent += 1 }
            record("P2 after no: both decisions sent as current", "all seats", bothCurrent, 3)
            store.shutdown()
        }

        // MARK: A replaced note never reaches any briefing or tool continuation (plain text search of the whole message)
        do {
            let pairs = [("claude", "codex"), ("codex", "grok"), ("grok", "claude")]
            var request = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) }), continuation = request, newerCarried = request
            for (index, phrasing) in MP2Text.animation.enumerated() {
                for (first, second) in pairs {
                    let seeded = try seed(notes: [scrapNote()], order: [first, second] + seats.filter { $0 != first && $0 != second }, openFloor: false)
                    let store = open(seeded.library)
                    defer { store.shutdown() }
                    await store.start(); try await connected(store)
                    MP2Recorder.reset()
                    MP2Recorder.reply = { agent, prompt in agent == first && prompt.contains("I-TURN-1") ? rememberBackOn : nil }
                    _ = try await turn(store, "I-TURN-1 Where do we stand on the welcome card animation?", to: [first])
                    MP2Recorder.reply = nil
                    guard let q = questions(store.conversation).first, yes(store, q) else { print("   replaced #\(index + 1) \(first)→\(second): no question to say yes to"); continue }
                    try await Task.sleep(for: .milliseconds(30))
                    MP2Recorder.reset(); MP2Recorder.holdNext = first
                    store.conversation.recipient = first + "," + second; store.conversation.draft = phrasing; store.send()
                    try await wait("replaced: the first teammate's turn is sent") { MP2Recorder.held != nil }
                    MP2Recorder.held!.answer("<<READ_PROJECT {\"action\":\"room_search\",\"query\":\"welcome card animation\",\"startLine\":1}>>")
                    try await wait("replaced: round finishes") { idle(store) && MP2Recorder.sends(second).count >= 1 && MP2Recorder.sends(first).count >= 2 }
                    let next = MP2Recorder.sends(first)[1], secondRequest = MP2Recorder.sends(second)[0], firstRequest = MP2Recorder.sends(first)[0]
                    if !next.contains("PROJECT READER RESULT") { print("   replaced #\(index + 1): no continuation") }
                    if ![firstRequest, secondRequest].contains(where: { $0.localizedCaseInsensitiveContains(MP2Text.scrap) }) { request[second]! += 1 } else { print("   replaced #\(index + 1) \(first)→\(second): a request carries the replaced note") }
                    if !next.localizedCaseInsensitiveContains(MP2Text.scrap) { continuation[first]! += 1 } else { print("   replaced #\(index + 1) \(first)→\(second): the continuation carries the replaced note") }
                    if [firstRequest, secondRequest, next].allSatisfy({ current($0, MP2Text.backOn) }) { newerCarried[first]! += 1 }
                    if index == 0 && first == "claude" { sample("Replaced: claude's room_search continuation after yes (whole message)", next) }
                }
            }
            for seat in seats { record("P2 replaced note absent from both teammates' whole requests (after yes)", seat, request[seat]!, 20) }
            for seat in seats { record("P2 replaced note absent from the first teammate's whole room_search continuation", seat, continuation[seat]!, 20) }
            for seat in seats { record("P2 the current decision is carried, as current, in all three messages", seat, newerCarried[seat]!, 20) }
        }

        // MARK: Forget across both sources, mid-turn
        do {
            let pairs = [("claude", "codex"), ("codex", "grok"), ("grok", "claude")]
            let page = settledPage.replacingOccurrences(of: "- Dec 14:", with: MP2Text.secretEntry + "\n- Dec 14:")
            var readInTurn = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) }), request = readInTurn, continuation = readInTurn, exercised = readInTurn, kept = readInTurn
            for (index, phrasing) in MP2Text.animation.enumerated() {
                for (first, second) in pairs {
                    let label = "forget #\(index + 1) \(first)→\(second)"
                    let secret = MemoryNote(kind: "decision", text: MP2Text.secretNote, author: ReplyScroll.userAuthor, createdAt: now.addingTimeInterval(-1_200), claim: .jasonDecision)
                    let seeded = try seed(notes: [secret], page: page, order: [first, second] + seats.filter { $0 != first && $0 != second }, openFloor: false)
                    let store = open(seeded.library)
                    defer { store.shutdown() }
                    await store.start(); try await connected(store)
                    MP2Recorder.reset(); MP2Recorder.holdNext = first
                    store.conversation.recipient = first + "," + second; store.conversation.draft = phrasing + " And the demo account?"; store.send()
                    try await wait("\(label): the first teammate's turn is sent") { MP2Recorder.held != nil }
                    let firstPrompt = MP2Recorder.sends(first)[0]
                    if firstPrompt.contains(MP2Text.secretWord) { exercised[first]! += 1 } else { print("   \(label): the fact was not in the first send (precondition)") }
                    guard let gone = note(store, MP2Text.secretNote) else { print("FAIL \(label): no note"); failures += 1; continue }
                    store.forgetMemory(gone, projectID: seeded.project)
                    try await Task.sleep(for: .milliseconds(100))
                    // (a) the teammate already working reads the Decisions page inside its running turn.
                    MP2Recorder.held!.answer("<<READ_PROJECT {\"action\":\"alexandria_read\",\"pageId\":\"\(seeded.settled.uuidString)\",\"startLine\":1,\"lineCount\":100}>>")
                    try await wait("\(label): round finishes") { idle(store) && MP2Recorder.sends(second).count >= 1 && MP2Recorder.sends(first).count >= 2 }
                    let next = MP2Recorder.sends(first)[1], secondRequest = MP2Recorder.sends(second)[0]
                    let reader = next.range(of: "PROJECT READER RESULT").map { String(next[$0.lowerBound...]) } ?? ""
                    if !reader.isEmpty && reader.contains("Dec 14:") && !reader.contains(MP2Text.secretWord) { readInTurn[first]! += 1 } else { print("   \(label): the Decisions page read in the running turn still has the fact (or was not read)") }
                    if !secondRequest.contains(MP2Text.secretWord) { request[second]! += 1 } else { print("   \(label): the next teammate's request carries the fact: \(lines(secondRequest, containing: MP2Text.secretWord))") }
                    if !next.contains(MP2Text.secretWord) { continuation[first]! += 1 } else { print("   \(label): the continuation carries the fact: \(lines(next, containing: MP2Text.secretWord))") }
                    if secondRequest.contains("Dec 11: Settings uses card pages") || secondRequest.contains("Settings uses card pages like Teammates; no nested tabs.") { kept[second]! += 1 }
                    if index == 0 && first == "claude" {
                        sample("Forget both sources: claude's first send, before the Forget (memory section)", memorySection(firstPrompt))
                        sample("Forget both sources: claude's continuation after the Forget (whole message)", next)
                        sample("Forget both sources: codex's request after the Forget (memory section)", memorySection(secondRequest))
                    }
                }
            }
            for seat in seats { record("P2 forget precondition: the fact was in the first teammate's send", seat, exercised[seat]!, 20) }
            for seat in seats { record("P2 forget (a): a Decisions-page read inside the running turn comes back without it", seat, readInTurn[seat]!, 20) }
            for seat in seats { record("P2 forget (b): the next teammate's whole request is without it", seat, request[seat]!, 20) }
            for seat in seats { record("P2 forget (b): the first teammate's whole continuation is without it", seat, continuation[seat]!, 20) }
            for seat in seats { record("P2 forget: the rest of the decisions still reach the next teammate", seat, kept[seat]!, 20) }
        }

        // MARK: Unrelated decision notes are never marked replaced or pending
        do {
            let seeded = try seed(notes: [scrapNote()])
            let store = open(seeded.library)
            await store.start(); try await connected(store)
            MP2Recorder.reset()
            try await conflictTurn(store)
            var unlabeled = 0, untouched = 0, checks = 0
            func audit(_ stage: String) async throws {
                let sent = try await turn(store, "What's settled about the welcome card, the dock icon, the installer, Settings and beta builds?")
                for seat in seats {
                    checks += 1
                    let text = sent[seat] ?? ""
                    if MP2Text.unrelated.allSatisfy({ lines(text, containing: $0).allSatisfy { !labeled($0) } }) { unlabeled += 1 } else { print("   unrelated \(stage) \(seat): an unrelated note is labeled") }
                }
                let notes = store.activeProject?.memory ?? []
                if MP2Text.unrelated.allSatisfy({ text in notes.first { $0.text == text }.map { !$0.isOutdated && $0.replacedBy == nil } ?? false }) { untouched += 1 } else { print("   unrelated \(stage): an unrelated note was changed") }
            }
            try await audit("while pending")
            if let q = questions(store.conversation).first { _ = yes(store, q) }
            try await Task.sleep(for: .milliseconds(50))
            try await audit("after yes")
            record("P2 unrelated notes never labeled pending or on hold (sends)", "all", unlabeled, checks)
            record("P2 unrelated notes never marked replaced or outdated (Project)", "all", untouched, 2)
            store.shutdown()
        }

        // MARK: Forgetting one side of an open conflict closes its question, which keeps none of the note's words
        do {
            let seeded = try seed(notes: [scrapNote()])
            let store = open(seeded.library)
            await store.start(); try await connected(store)
            MP2Recorder.reset()
            try await conflictTurn(store)
            let before = questions(store.conversation).count
            if let newer = note(store, MP2Text.backOn) { store.forgetMemory(newer, projectID: seeded.project) }
            try await Task.sleep(for: .milliseconds(50))
            let message = store.conversation.messages.first { $0.author == "Silkwire" && $0.detail == "Memory question" }
            let words = [message?.text ?? "", message?.ask?.question ?? ""].joined(separator: " ")
            check(before == 1 && message != nil && message?.ask?.isOpen == false && !words.localizedCaseInsensitiveContains("back on"),
                  "forget one side: the question closes and keeps none of the forgotten note's words")
            check(note(store, MP2Text.scrap).map { !$0.isOutdated } ?? false, "forget one side: the other decision stays current")
            let sent = try await turn(store, "Plan it.")
            check(seats.allSatisfy { current(sent[$0] ?? "", MP2Text.scrap) && !(sent[$0] ?? "").localizedCaseInsensitiveContains(MP2Text.backOn) }, "forget one side: every seat gets the remaining decision as current")
            store.shutdown()
        }

        // MARK: fix-1 (Codex) 1: Forget "Enable automatic project backups" never takes "Never enable automatic project backups"
        let backupPage = settledPage.replacingOccurrences(of: "- Dec 14:", with: MP2Text.backupExact + "\n- Dec 14:") + "\n" + MP2Text.backupOpposite
        func backupNote() -> MemoryNote { MemoryNote(kind: "decision", text: MP2Text.backupNote, author: "Codex", createdAt: now.addingTimeInterval(-1_500)) }
        /// Collects "P2F1 <kind> <index> <seat> PASS|FAIL" lines from a child process.
        func tally(_ outcome: Outcome, into rows: inout [String: [String: Int]], label: String) {
            for line in outcome.output.split(separator: "\n") where line.hasPrefix("P2F1 ") {
                let f = line.split(separator: " ", maxSplits: 5).map(String.init)
                guard f.count >= 5 else { continue }
                if f[4] == "PASS" { rows[f[1], default: [:]][f[3], default: 0] += 1 } else { print("   \(label) restart #\(Int(f[2])! + 1) \(f[1]) \(f[3]) did not pass" + (f.count > 5 ? ": " + f[5] : "")) }
            }
        }
        do {
            let pairs = [("claude", "codex"), ("codex", "grok"), ("grok", "claude")]
            var exercised = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) }), onPage = exercised, readInTurn = exercised, request = exercised, continuation = exercised
            for (index, phrasing) in MP2Text.animation.enumerated() {
                for (first, second) in pairs {
                    let label = "opposite #\(index + 1) \(first)→\(second)"
                    let seeded = try seed(notes: [backupNote()], page: backupPage, order: [first, second] + seats.filter { $0 != first && $0 != second }, openFloor: false)
                    let store = open(seeded.library)
                    defer { store.shutdown() }
                    await store.start(); try await connected(store)
                    MP2Recorder.reset(); MP2Recorder.holdNext = first
                    store.conversation.recipient = first + "," + second; store.conversation.draft = phrasing + " And automatic project backups?"; store.send()
                    try await wait("\(label): the first teammate's turn is sent") { MP2Recorder.held != nil }
                    let firstPrompt = MP2Recorder.sends(first)[0]
                    if hasEntry(firstPrompt, MP2Text.backupOpposite) && hasEntry(firstPrompt, MP2Text.backupExact) && firstPrompt.contains(MP2Text.backupNote) { exercised[first]! += 1 }
                    else { print("   \(label): the first send did not carry both entries and the note (precondition)") }
                    guard let gone = note(store, MP2Text.backupNote) else { print("FAIL \(label): no note"); failures += 1; continue }
                    store.forgetMemory(gone, projectID: seeded.project)
                    try await Task.sleep(for: .milliseconds(100))
                    let body = decisionsPage(store)?.body.components(separatedBy: "\n") ?? []
                    if body.contains(MP2Text.backupOpposite) && !body.contains(MP2Text.backupExact) { onPage[first]! += 1 } else { print("   \(label): the page lost the opposite entry or kept the forgotten one") }
                    MP2Recorder.held!.answer(readPage(seeded.settled))
                    try await wait("\(label): round finishes") { idle(store) && MP2Recorder.sends(second).count >= 1 && MP2Recorder.sends(first).count >= 2 }
                    let next = MP2Recorder.sends(first)[1], secondRequest = MP2Recorder.sends(second)[0]
                    let reader = next.range(of: "PROJECT READER RESULT").map { String(next[$0.lowerBound...]) } ?? ""
                    if !reader.isEmpty && keepsOpposite(reader) { readInTurn[first]! += 1 } else { print("   \(label): the Decisions-page read in the running turn lost the opposite entry or kept the forgotten one") }
                    if keepsOpposite(secondRequest) { request[second]! += 1 } else { print("   \(label): the next teammate's request: \(lines(secondRequest, containing: "project backups"))") }
                    if keepsOpposite(next) { continuation[first]! += 1 } else { print("   \(label): the continuation: \(lines(next, containing: "project backups"))") }
                    if index == 0 && first == "claude" {
                        sample("fix-1 opposite: claude's first send, before the Forget (memory section)", memorySection(firstPrompt))
                        sample("fix-1 opposite: claude's continuation after the Forget (whole message)", next)
                        sample("fix-1 opposite: codex's request after the Forget (memory section)", memorySection(secondRequest))
                        sample("fix-1 opposite: the Decisions page after the Forget", body.joined(separator: "\n"))
                    }
                }
            }
            for seat in seats { record("F1 opposite precondition: both entries and the note in the first teammate's send", seat, exercised[seat]!, 20) }
            for seat in seats { record("F1 opposite: the page keeps the complete opposite entry and loses the forgotten one", seat, onPage[seat]!, 20) }
            for seat in seats { record("F1 opposite: a Decisions-page read inside the running turn keeps the complete opposite entry", seat, readInTurn[seat]!, 20) }
            for seat in seats { record("F1 opposite: the next teammate's whole request keeps the complete opposite entry", seat, request[seat]!, 20) }
            for seat in seats { record("F1 opposite: the first teammate's whole continuation keeps the complete opposite entry", seat, continuation[seat]!, 20) }
        }
        do {
            // Across restarts: Forget once, then 10 fresh processes each send a message to every seat and
            // have every seat read the Decisions page in a tool continuation.
            let box = try simulatedMac("Opposite")
            defer { try? files.removeItem(at: box.mac) }
            _ = try writeLibrary(at: box.library, notes: [backupNote()], page: backupPage)
            var rows: [String: [String: Int]] = [:]
            let result = try await sequence(box, [("forget-backup", 0)] + (0..<10).map { ("opposite", $0) }) { _, outcome in tally(outcome, into: &rows, label: "opposite") }
            for problem in result.problems { print("   opposite restart process problem: " + problem) }
            check(result.problems.isEmpty && result.pids.count == 11 && Set(result.pids).count == 11, "opposite restart: 11 separate processes on one library (the Forget, then 10), each gone before the next")
            check(rows["forgot"]?["all"] == 1, "opposite restart: the Forget process forgot the note")
            print("PROCESS IDS opposite restart: parent \(getpid()) · " + result.pids.map(String.init).joined(separator: " · "))
            record("F1 opposite after restart: the page keeps the complete opposite entry", "all", rows["page"]?["all"] ?? 0, 10)
            for seat in seats { record("F1 opposite after restart: whole request keeps the complete opposite entry", seat, rows["request"]?[seat] ?? 0, 10) }
            for seat in seats { record("F1 opposite after restart: Decisions-page continuation keeps the complete opposite entry", seat, rows["continuation"]?[seat] ?? 0, 10) }
        }

        // MARK: fix-2 (Codex): an ID decides; without one, only a complete entry with the note's exact text goes
        func fixedNote(_ id: UUID, _ author: String, ago: Double) -> MemoryNote { MemoryNote(id: id, kind: "decision", text: MP2Text.backupNote, author: author, createdAt: now.addingTimeInterval(-ago)) }
        let others = MP2Text.backupOthers, own = MP2Text.backupOwn
        let othersPage = settledPage + "\n\n## Backups\n" + (own + others + [MP2Text.backupBare + "\n  " + MP2Text.backupParked]).joined(separator: "\n")
        let twinsPage = settledPage + "\n\n## Backups\n" + [MP2Text.backupExact, own[4], MP2Text.twinEntry].joined(separator: "\n")
        // fix-3 (Codex): the same words signed by another author, without an ID, are that author's entry.
        let signedPage = settledPage + "\n\n## Backups\n" + (MP2Text.signedOwn + MP2Text.signedByOthers).joined(separator: "\n")
        for (name, page, notes, kept, keptPage) in [
            ("other entries", othersPage, [fixedNote(MP2Text.backupID, "Codex", ago: 1_500)], keepsOthers, keepsOthers),
            ("identical notes", twinsPage, [fixedNote(MP2Text.backupID, "Codex", ago: 1_500), fixedNote(MP2Text.twinID, "Claude", ago: 1_400)], keepsTwin, keepsTwinPage),
            ("signed entries", signedPage, [fixedNote(MP2Text.backupID, "Codex", ago: 1_500)], keepsSigned, keepsSigned),
        ] as [(String, String, [MemoryNote], (String) -> Bool, (String) -> Bool)] {
            let fix = name == "signed entries" ? "3" : "2"
            var exercised = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) }), onPage = exercised, readInTurn = exercised, request = exercised, continuation = exercised
            for (index, phrasing) in MP2Text.animation.enumerated() {
                for (first, second) in [("claude", "codex"), ("codex", "grok"), ("grok", "claude")] {
                    let label = "\(name) #\(index + 1) \(first)→\(second)"
                    let seeded = try seed(notes: notes, page: page, order: [first, second] + seats.filter { $0 != first && $0 != second }, openFloor: false)
                    let store = open(seeded.library)
                    defer { store.shutdown() }
                    await store.start(); try await connected(store)
                    MP2Recorder.reset(); MP2Recorder.holdNext = first
                    store.conversation.recipient = first + "," + second; store.conversation.draft = phrasing + " And automatic project backups?"; store.send()
                    try await wait("\(label): the first teammate's turn is sent") { MP2Recorder.held != nil }
                    let firstPrompt = MP2Recorder.sends(first)[0], before = carriedLines(firstPrompt)
                    let entries = page.components(separatedBy: "\n").filter { $0.localizedCaseInsensitiveContains("automatic project backups") || $0.contains(MP2Text.backupParked) }.map { $0.trimmingCharacters(in: .whitespaces) }
                    if entries.count >= 3 && entries.allSatisfy(before.contains) && notes.allSatisfy({ note in before.contains { $0.hasPrefix("- [decision]") && $0.contains("note " + note.id.uuidString) } }) { exercised[first]! += 1 }
                    else { print("   \(label): the first send did not carry every entry and note (precondition): missing \(entries.filter { !before.contains($0) })") }
                    guard let gone = store.activeProject?.memory?.first(where: { $0.id == MP2Text.backupID }) else { print("FAIL \(label): no note"); failures += 1; continue }
                    store.forgetMemory(gone, projectID: seeded.project)
                    try await Task.sleep(for: .milliseconds(100))
                    let body = decisionsPage(store)?.body ?? ""
                    if keptPage(body) { onPage[first]! += 1 } else { print("   \(label): the page: \(lines(body, containing: "project backups"))") }
                    MP2Recorder.held!.answer(readPage(seeded.settled))
                    try await wait("\(label): round finishes") { idle(store) && MP2Recorder.sends(second).count >= 1 && MP2Recorder.sends(first).count >= 2 }
                    let next = MP2Recorder.sends(first)[1], secondRequest = MP2Recorder.sends(second)[0]
                    let reader = next.range(of: "PROJECT READER RESULT").map { String(next[$0.lowerBound...]) } ?? ""
                    if keptPage(reader) { readInTurn[first]! += 1 } else { print("   \(label): the Decisions-page read in the running turn did not pass") }
                    if kept(secondRequest) { request[second]! += 1 } else { print("   \(label): the next teammate's request: \(lines(secondRequest, containing: "project backups"))") }
                    // The memory before the reader result is the running turn's own, scrubbed in place: it must pass without the fresh page read.
                    if kept(memorySection(next)) && kept(next) { continuation[first]! += 1 } else { print("   \(label): the continuation: \(lines(memorySection(next), containing: "project backups"))") }
                    if index == 0 && first == "claude" {
                        sample("fix-\(fix) \(name): claude's first send, before the Forget (memory section)", memorySection(firstPrompt))
                        sample("fix-\(fix) \(name): claude's continuation after the Forget (whole message)", next)
                        sample("fix-\(fix) \(name): codex's request after the Forget (memory section)", memorySection(secondRequest))
                        sample("fix-\(fix) \(name): the Decisions page after the Forget", body)
                    }
                }
            }
            let what = fix == "3" ? "every entry another author signed stays, the forgotten author's and the note ID's go" : name == "other entries" ? "every entry with other extra words stays whole, the note's own entries go" : "the identical note and its entry stay, the forgotten note's entry goes"
            for seat in seats { record("F\(fix) \(name) precondition: every entry and note in the first teammate's send", seat, exercised[seat]!, 20) }
            for seat in seats { record("F\(fix) \(name), page: \(what)", seat, onPage[seat]!, 20) }
            for seat in seats { record("F\(fix) \(name), Decisions-page read inside the running turn: \(what)", seat, readInTurn[seat]!, 20) }
            for seat in seats { record("F\(fix) \(name), the next teammate's whole request: \(what)", seat, request[seat]!, 20) }
            for seat in seats { record("F\(fix) \(name), the first teammate's whole continuation: \(what)", seat, continuation[seat]!, 20) }

            // Across restarts: the Forget in one process, then 10 fresh ones; for the identical notes, the other is then forgotten too.
            let twins = name == "identical notes"
            let box = try simulatedMac(twins ? "Twins" : fix == "3" ? "Signed" : "Others")
            defer { try? files.removeItem(at: box.mac) }
            _ = try writeLibrary(at: box.library, notes: notes, page: page)
            var rows: [String: [String: Int]] = [:]
            let steps = [("forget-backup-id", 0)] + (0..<10).map { (twins ? "twins" : fix == "3" ? "signed" : "others", $0) } + (twins ? [("forget-twin-id", 0), ("twins-gone", 0)] : [])
            let result = try await sequence(box, steps) { _, outcome in tally(outcome, into: &rows, label: name) }
            for problem in result.problems { print("   \(name) restart process problem: " + problem) }
            check(result.problems.isEmpty && result.pids.count == steps.count && Set(result.pids).count == steps.count, "fix-\(fix) \(name) restart: \(steps.count) separate processes on one library, each gone before the next")
            check(rows["forget-backup-id"]?["all"] == 1, "fix-\(fix) \(name) restart: the Forget process forgot the note")
            print("PROCESS IDS fix-\(fix) \(name) restart: parent \(getpid()) · " + result.pids.map(String.init).joined(separator: " · "))
            record("F\(fix) \(name) after restart, page: \(what)", "all", rows["page"]?["all"] ?? 0, 10)
            for seat in seats { record("F\(fix) \(name) after restart, whole request: \(what)", seat, rows["request"]?[seat] ?? 0, 10) }
            for seat in seats { record("F\(fix) \(name) after restart, Decisions-page continuation: \(what)", seat, rows["continuation"]?[seat] ?? 0, 10) }
            if twins {
                check(rows["forget-twin-id"]?["all"] == 1 && rows["gone-page"]?["all"] == 1, "fix-2 identical notes: forgetting the other one too takes the remaining entries off the page")
                record("F2 identical notes, both forgotten: no request carries the words", "all seats", seats.map { rows["gone"]?[$0] ?? 0 }.reduce(0, +), 3)
            }
        }

        // fix-3: a name this library has recorded two teammates under is unclear, so an entry signed with it stays.
        do {
            let seeded = try seed(notes: [fixedNote(MP2Text.backupID, "Codex", ago: 1_500)], page: signedPage, openFloor: false)
            // As an open library records it (ConversationStore.start's AskAskers.sharedNow).
            let file = seeded.library.appendingPathComponent("workspace.json")
            var workspace = try JSONDecoder().decode(ConversationWorkspace.self, from: Data(contentsOf: file))
            workspace.preferences.sharedTeammateNames = ["codex"]
            try JSONEncoder().encode(workspace).write(to: file)
            let store = open(seeded.library)
            defer { store.shutdown() }
            await store.start(); try await connected(store)
            if let gone = store.activeProject?.memory?.first(where: { $0.id == MP2Text.backupID }) { store.forgetMemory(gone, projectID: seeded.project) }
            let body = decisionsPage(store)?.body ?? ""
            check(hasEntry(body, MP2Text.signedOwn[0]) && !body.contains(MP2Text.backupID.uuidString), "fix-3 shared name: an entry signed with a name two teammates have had stays; the one with the note's ID goes")
        }

        // MARK: fix-1 (Codex) 2: two teammates' versions of one pending decision; forgetting one leaves the question open
        do {
            let seeded = try seed(notes: [scrapNote()])
            let store = open(seeded.library)
            await store.start(); try await connected(store)
            MP2Recorder.reset()
            try await twoVersions(store)
            let before = store.activeProject?.memoryQuestions ?? []
            check(allQuestions(store).count == 1 && before.count == 1 && before.first?.newer.count == 2 && note(store, MP2Text.otherVersion)?.pending != nil && note(store, MP2Text.backOn)?.pending != nil,
                  "versions precondition: one open question, both teammates' versions waiting on it")
            if let q = allQuestions(store).first { sample("fix-1 versions: the question before the Forget", q.text + "\nQ: " + (q.ask?.question ?? "")) }
            if let claudes = note(store, MP2Text.backOn) { store.forgetMemory(claudes, projectID: seeded.project) }
            try await Task.sleep(for: .milliseconds(50))
            let state = standingQuestion(store)
            if !state.ok { print("   versions: " + state.detail) }
            record("F1 versions: the question stays open, naming the version left (room and Project)", "all", state.ok ? 1 : 0, 1)
            if let q = allQuestions(store).first { sample("fix-1 versions: the question after one version is forgotten", q.text + "\nQ: " + (q.ask?.question ?? "") + "\nOpen: \(q.ask?.isOpen == true)") }
            var requests = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) }), continuations = requests
            for (index, phrasing) in MP2Text.animation.enumerated() {
                let sent = try await turn(store, phrasing)
                for seat in seats {
                    if versionPending(sent[seat] ?? "") { requests[seat]! += 1 } else { print("   versions #\(index + 1) \(seat): \(lines(memorySection(sent[seat] ?? ""), containing: "animation"))") }
                }
                if index == 0, let claude = sent["claude"] { sample("fix-1 versions: claude memory section after the Forget", memorySection(claude)) }
            }
            for (index, seat) in (seats + seats + seats).enumerated() {
                guard let version = note(store, MP2Text.otherVersion) else { break }
                let round = try await heldRound(store, seat, MP2Text.animation[index], read: { readPage(version.id) })
                if versionPendingOrUnchanged(round.request) && versionPendingInReader(round.continuation) { continuations[seat]! += 1 } else { print("   versions continuation #\(index + 1) \(seat) did not pass") }
            }
            for seat in seats { record("F1 versions: whole request sends the version left as pending, the existing one current, the forgotten one nowhere", seat, requests[seat]!, 20) }
            for seat in seats { record("F1 versions: the tool continuation reads the version left as pending", seat, continuations[seat]!, 3) }
            let stillState = standingQuestion(store)
            record("F1 versions: still open after 29 more messages", "all", stillState.ok ? 1 : 0, 1)
            store.shutdown()
        }
        do {
            // Across restarts: one process saves both versions and forgets Claude's, 10 fresh processes each
            // check the question and send to every seat, and a last one says yes.
            let box = try simulatedMac("Versions")
            defer { try? files.removeItem(at: box.mac) }
            _ = try writeLibrary(at: box.library, notes: [scrapNote()])
            var rows: [String: [String: Int]] = [:]
            let result = try await sequence(box, [("versions-setup", 0)] + (0..<10).map { ("versions", $0) } + [("versions-yes", 0)]) { _, outcome in tally(outcome, into: &rows, label: "versions") }
            for problem in result.problems { print("   versions restart process problem: " + problem) }
            check(result.problems.isEmpty && result.pids.count == 12 && Set(result.pids).count == 12, "versions restart: 12 separate processes on one library, each gone before the next")
            print("PROCESS IDS versions restart: parent \(getpid()) · " + result.pids.map(String.init).joined(separator: " · "))
            check(rows["setup"]?["all"] == 1, "versions restart setup: one question with both versions; after one is forgotten it stays open, naming the other")
            record("F1 versions after restart: the question is still open, naming the version left", "all", rows["state"]?["all"] ?? 0, 10)
            record("F1 versions after restart: still open after each process's messages", "all", rows["state-after"]?["all"] ?? 0, 10)
            for seat in seats { record("F1 versions after restart: whole request sends the version left as pending", seat, rows["request"]?[seat] ?? 0, 10) }
            for seat in seats { record("F1 versions after restart: the tool continuation reads the version left as pending", seat, rows["continuation"]?[seat] ?? 0, 10) }
            check(rows["yes"]?["all"] == 1, "versions: after the restarts, the user's yes replaces the existing decision with the version left")
            record("F1 versions after restart and yes: the version left is sent as current, nothing else", "all", seats.map { rows["after-yes"]?[$0] ?? 0 }.reduce(0, +), 3)
        }

        print(failures == 0 ? "MemoryPartTwoTests: all required checks passed" : "MemoryPartTwoTests: \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
