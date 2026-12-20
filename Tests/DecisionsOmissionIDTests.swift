import Foundation
import AppKit

// memory-part1 fix-3: a forgotten, corrected or outdated note must leave "Left out for space" even
// when its opening words hold the punctuation that line is written with (quotation marks,
// semicolons, commas, em dashes), e.g. Use “Dawn”; “Dusk” stays private. Real ConversationStore and
// NativeRoom; scripted Claude and Codex seats that prove a live session and a stateless Grok seat.
//
// Every check is a plain search of the whole text a seat's transport was asked to send: this test
// never splits or reads the omission line, so it shares nothing with how Silkwire writes or edits it.
// Disposable libraries only. Uses only API that exists at 3fe77cc9, so the same checks show the
// failure there.

@MainActor final class DOIRecorder {
    static var sent: [(agent: String, text: String)] = []
    /// The seat whose next send is held (no reply) until the test releases it.
    static var holdNext: String?
    static var held: DOISeat?
    static func reset() { sent = []; holdNext = nil; held = nil }
    static func sends(_ agent: String) -> [String] { sent.filter { $0.agent == agent }.map(\.text) }
}

/// Grok's shape: proves nothing about its session, so every turn is sent in full.
@MainActor class DOISeat: NativeAgentTransport {
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    init(_ agent: String) { self.agent = agent }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        DOIRecorder.sent.append((agent, text))
        if DOIRecorder.holdNext == agent { DOIRecorder.holdNext = nil; DOIRecorder.held = self; return }
        answer("Noted.")
    }
    func answer(_ text: String) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(3))
            self?.eventHandler?(.delta(text)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    /// The held reply ends in a tool request, so the room sends this seat a continuation.
    func releaseWithSearch() { answer("<<READ_PROJECT {\"action\":\"room_search\",\"query\":\"welcome card\",\"startLine\":1}>>") }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() { identity = nil }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}
/// Claude's and Codex's shape: proves its live session, so standing sections go as pointers.
@MainActor final class DOISession: DOISeat, NativeContextRetention {
    var epoch = UUID().uuidString
    var retainedContextEpoch: String? { identity == nil ? nil : epoch }
}

@main struct DecisionsOmissionIDTests {
    /// One round's forgettable note: its opening (at most nine words, so all of it is the note's
    /// name when it is left out) and the made-up words in it, none of which occurs anywhere else.
    struct Phrasing { var opening: String; var madeUp: [String]; var question: String }
    static let phrasings: [Phrasing] = [
        .init(opening: "Use “Dawn”; “Dusk” stays private.", madeUp: ["Dawn", "Dusk"], question: "How should the welcome card logo animation work?"),
        .init(opening: "Keep “Vorlane”; “Quisset” — never both, per Brask.", madeUp: ["Vorlane", "Quisset", "Brask"], question: "What did we decide about the welcome card logos?"),
        .init(opening: "“Thimbrel”; “Ostaval”, said Pruneth — final, no revisits.", madeUp: ["Thimbrel", "Ostaval", "Pruneth"], question: "Remind me of the logo animation agreements."),
        .init(opening: "Mark “Ezzerine, Calloway”; “Drumbeck” — rejected; see Holvek.", madeUp: ["Ezzerine", "Calloway", "Drumbeck", "Holvek"], question: "Claude, what's settled for the welcome card animation?"),
        .init(opening: "Name “Quorra”; “Lintrel”; “Vashmoor” — all three, Fennic.", madeUp: ["Quorra", "Lintrel", "Vashmoor", "Fennic"], question: "Codex, anything I should know before touching the welcome card logos?"),
        .init(opening: "Swap “Ombrith” — then “Peldane”; “Sarrowick”, but slowly.", madeUp: ["Ombrith", "Peldane", "Sarrowick"], question: "Grok, what are the agreements for the logo sequence?"),
        .init(opening: "The “Gallowmere”; “Tressida” pairing, approved by Ivenholt, stands.", madeUp: ["Gallowmere", "Tressida", "Ivenholt"], question: "What happens on first launch with the welcome card?"),
        .init(opening: "Ship “Brennick”; “Aldervane” — but, per \"Yossle\", not Fridays.", madeUp: ["Brennick", "Aldervane", "Yossle"], question: "Walk me through the welcome card animation choices."),
        .init(opening: "“Corvane”; “Mirethol” — two words, one Kaldrin decision.", madeUp: ["Corvane", "Mirethol", "Kaldrin"], question: "Which choices cover the logos on the welcome card?"),
        .init(opening: "Rule: “Spindrel”; “Hobbesley”, \"Narwick\"; Ultrane leads.", madeUp: ["Spindrel", "Hobbesley", "Narwick", "Ultrane"], question: "Before we change the logo animation, what's already agreed?"),
        .init(opening: "— “Feldspire”; “Quillon” — owners, Torvald, Ashgrove.", madeUp: ["Feldspire", "Quillon", "Torvald", "Ashgrove"], question: "What's our approach for the first launch animation?"),
        .init(opening: "Prefer “Wexmoor” over “Dallowyn”; “Tirrel” wins — Ossaby.", madeUp: ["Wexmoor", "Dallowyn", "Tirrel", "Ossaby"], question: "Is there anything settled about the welcome card sequence?"),
        .init(opening: "“Brimwell”, “Cantrose”; “Ellisand” — pivotal, says Marrowind.", madeUp: ["Brimwell", "Cantrose", "Ellisand", "Marrowind"], question: "Summarize the welcome card logo choices."),
        .init(opening: "Never “Juncastle”; “Kelloway” — Ristane, Bowerby agreed.", madeUp: ["Juncastle", "Kelloway", "Ristane", "Bowerby"], question: "I'm about to edit the launch animation. What should I keep?"),
        .init(opening: "Label “Nimbreth”; “Oswyck” then; Pallister, Quenby sign.", madeUp: ["Nimbreth", "Oswyck", "Pallister", "Quenby"], question: "What did the team settle on for the logos?"),
        .init(opening: "“Rothgate”; “Sallowmere” — Teague, Ulverby, Vantress concur.", madeUp: ["Rothgate", "Sallowmere", "Teague", "Ulverby", "Vantress"], question: "List what we agreed for the welcome card."),
        .init(opening: "Tag “Wendrel”; “Xanthorpe”, “Yarrowby” — Zellick decided.", madeUp: ["Wendrel", "Xanthorpe", "Yarrowby", "Zellick"], question: "Any constraints on the logo animation?"),
        .init(opening: "Choose “Abernoth”; “Bexley-Crane” — Corliss, Dunmoor, Ellery.", madeUp: ["Abernoth", "Bexley-Crane", "Corliss", "Dunmoor", "Ellery"], question: "How do the welcome card logos come in on first launch?"),
        .init(opening: "Set “Faircloth”; “Gildersleeve”; \"Hathersage\" — Inchcape, Jessop.", madeUp: ["Faircloth", "Gildersleeve", "Hathersage", "Inchcape", "Jessop"], question: "What are the welcome card animation choices again?"),
        .init(opening: "Pin “Kilbride”; “Lammermoor” — Maddox, Netherby, Oakhurst.", madeUp: ["Kilbride", "Lammermoor", "Maddox", "Netherby", "Oakhurst"], question: "Quick refresher on the logo sequence for the welcome card, please."),
    ]
    static let scope = "Scope: the welcome card logo animation sequence on first launch (all logos)."
    static func phraseNote(_ p: Phrasing) -> String { p.opening + " The teal ring stays outside the circle edge. " + scope }
    static var controlNote: String { "Kestrel rule for the welcome card: logo animation keeps a 12 px gutter beside the copy block. " + scope }
    /// Six newer notes: with the two above, at most eight are left out, all of them named.
    static let fillers = [
        "Brand blue is #1F6FEB at 100 percent, never tinted toward violet on dark backgrounds or in screenshots.",
        "Partner marks keep their own colors; nobody recolors a partner mark to match our palette.",
        "The row holds at most six marks; a seventh partner waits for the next release instead of shrinking the row.",
        "Marks sit on a 44 pt baseline grid with 20 pt between them, centered under the headline text.",
        "Reduce Motion shows every mark at once with no movement, and VoiceOver reads the partner names in row order.",
        "Dark appearance uses the light-on-dark versions supplied by partners, never an automatic inversion.",
    ]
    /// Words from each other note's first nine, so present whether it travels in full or by name.
    static let otherMarkers = ["#1F6FEB", "Partner marks keep", "row holds at most", "Marks sit on", "Reduce Motion shows", "Dark appearance uses", "Kestrel rule"]
    /// The corrected wording replaces the whole made-up opening. It keeps the shared scope sentence,
    /// so only the old note's own words count as changed (DailyPage.restates).
    static var correctedText: String { "Welcome card logos: the teal ring stays inside the circle edge. " + scope }
    static let leftOutPrefix = "Left out for space: "

    enum Mode: String, CaseIterable { case forget = "Forget", correct = "correction", outdated = "Mark outdated" }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        let seats = ["claude", "codex", "grok"]
        // Each seat speaks first in one pair and second in another: every seat's request and every
        // seat's continuation are checked, 20 phrasings each.
        let pairs = [("claude", "codex"), ("codex", "grok"), ("grok", "claude")]
        var failures = 0
        func record(_ scenario: String, _ seat: String, _ passed: Int, _ total: Int) {
            print("RESULT \(scenario) \(seat) \(passed)/\(total)")
            if passed != total { failures += 1 }
        }
        func sample(_ title: String, _ text: String) { print("=== SAMPLE BEGIN \(title) ===\n" + text + "\n=== SAMPLE END \(title) ===") }

        let files = FileManager.default
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("DecisionsOmissionID-" + UUID().uuidString)
        defer { try? files.removeItem(at: root); AgentBriefing.folderOverride = nil; LeanBriefing.fullEveryTurnOverride = nil; UserIdentity.invalidate() }
        let oldGrok = GrokSeat.current
        defer { GrokSeat.activate(oldGrok) }
        LeanBriefing.fullEveryTurnOverride = false
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        var grokPreferences = GrokTeammatePreferences(); grokPreferences.created = true; grokPreferences.name = "Grok"
        let now = Date()

        struct Seeded { var library: URL; var project: UUID; var room: UUID; var other: UUID; var phraseID: UUID; var cite: UUID }
        var made = 0
        /// A fresh disposable library: "My Project", no decisions page, the three seats, a team room,
        /// and enough shared decision notes to overflow the decisions section's 2,000 characters.
        func seed(_ phrasing: Phrasing, order: [String], background: Bool = false) throws -> Seeded {
            made += 1
            let library = root.appendingPathComponent("library-\(made)", isDirectory: true)
            try files.createDirectory(at: library, withIntermediateDirectories: true)
            var notes: [MemoryNote] = []
            for (index, text) in fillers.enumerated() {
                notes.append(MemoryNote(kind: "decision", text: "Welcome card logos: " + text + " " + scope, author: ReplyScroll.userAuthor,
                                        createdAt: now.addingTimeInterval(-Double(index + 1) * 3_600), claim: .jasonDecision))
            }
            let forgettable = MemoryNote(kind: "decision", text: phraseNote(phrasing), author: ReplyScroll.userAuthor, createdAt: now.addingTimeInterval(-30 * 3_600), claim: .jasonDecision)
            let control = MemoryNote(kind: "decision", text: controlNote, author: ReplyScroll.userAuthor, createdAt: now.addingTimeInterval(-31 * 3_600), claim: .jasonDecision)
            notes += [forgettable, control]
            var p = Project(); p.name = "My Project"; p.participants = order; p.replyOrder = ReplyOrdering.fixed.rawValue
            p.memory = notes
            p.library = try ProjectMemory.updatedPages([], notes: notes, roomID: nil, requestID: nil, now: now)
            var room = Conversation(); room.projectID = p.id; room.title = "Collaboration"; room.recipient = order.joined(separator: ",")
            let cite = Message(author: ReplyScroll.userAuthor, text: "Change of plan: " + correctedText, state: "sent", requestId: "seed-1", createdAt: now.addingTimeInterval(-600))
            room.messages = [cite, Message(author: "Claude", text: "Understood.", state: "completed", requestId: "seed-1", createdAt: now.addingTimeInterval(-590))]
            // One teammate at a time (open floor off), so the second is sent only after the first.
            var preferences = WorkspacePreferences(); preferences.grok = grokPreferences; preferences.openFloor = false; preferences.backgroundRoom = background
            var other = Conversation(); other.projectID = p.id; other.title = "Other room"; other.recipient = order.joined(separator: ",")
            var workspace = ConversationWorkspace(activeID: room.id, conversations: [room, other], projects: [p], preferences: preferences); workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
            return Seeded(library: library, project: p.id, room: room.id, other: other.id, phraseID: forgettable.id, cite: cite.id)
        }
        func open(_ library: URL) -> ConversationStore {
            let env = WorkspaceEnvironment(staging: true, library: library)
            return ConversationStore(directory: library, transportFactory: { agent, _ -> any NativeAgentTransport in
                agent == "grok" ? DOISeat(agent) : DOISession(agent)
            }, environment: env, workspaceSandbox: env, sqlite: true)
        }
        func wait(_ label: String, seconds: Double = 30, _ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < deadline else { print("FAIL timed out: " + label); failures += 1; throw nativeFailure("timed out: " + label) }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        func idle(_ store: ConversationStore) -> Bool { !store.busy && store.conversation.messages.allSatisfy { !["queued", "streaming", "sending"].contains($0.state) } }
        /// The Project memory section, for the samples only (no check reads it).
        func memorySection(_ prompt: String) -> String {
            guard let start = prompt.range(of: TeamMemory.header) else { return "(no Project memory section)" }
            let tail = prompt[start.lowerBound...]
            let ends = ["\nTASK BOARDS AND RECEIPTS", "\nSHARED ROOM HISTORY", "\nNEW IN THIS ROOM", "\n" + LeanBriefing.summaryHeader, "\nPROJECT READER RESULT", "\n[{", "\n[]"]
            let end = ends.compactMap { tail.range(of: $0)?.lowerBound }.min() ?? tail.endIndex
            return String(tail[..<end])
        }
        // Plain searches of the whole message.
        /// The note's opening, or any one of its made-up words (case ignored), anywhere.
        func carriesPhrase(_ text: String, _ p: Phrasing) -> Bool {
            let lower = text.lowercased()
            return text.contains(p.opening) || p.madeUp.contains { lower.contains($0.lowercased()) }
        }
        /// Where the message still carries the note, for the log.
        func whereCarried(_ text: String, _ p: Phrasing) -> String {
            let found = p.madeUp.filter { text.lowercased().contains($0.lowercased()) }
            guard let word = found.first, let range = text.range(of: word, options: .caseInsensitive) else { return "(opening only)" }
            let from = text.index(range.lowerBound, offsetBy: -80, limitedBy: text.startIndex) ?? text.startIndex
            let to = text.index(range.upperBound, offsetBy: 80, limitedBy: text.endIndex) ?? text.endIndex
            return "\(found) …" + text[from..<to].replacingOccurrences(of: "\n", with: "⏎") + "…"
        }
        /// The untouched note still travels: its first words are there (named or in full).
        func carriesControl(_ text: String) -> Bool { text.contains("Kestrel rule") }
        /// The note is named as left out, not sent in full: its opening follows an opening quote,
        /// and the message says something was left out for space.
        func namesPhrase(_ text: String, _ p: Phrasing) -> Bool { text.contains(leftOutPrefix) && text.contains("“" + p.opening) }
        /// Another note is named as left out beside it.
        func namesAnother(_ text: String) -> Bool { text.contains("“Kestrel rule") || text.contains("“Welcome card logos:") }
        let opener = "Use “Dawn”; “Dusk” stays private."
        precondition(phrasings[0].opening == opener && phrasings.count == 20, "the brief's example is phrasing #1")
        for p in phrasings {
            precondition(p.opening.split(whereSeparator: \.isWhitespace).count <= 9 && p.opening.contains("”; “") && p.madeUp.allSatisfy { p.opening.contains($0) }, "fixture: \(p.opening)")
        }

        // MARK: A note changes while a round is running
        for mode in Mode.allCases {
            var exercisedCount = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) })
            var request = exercisedCount, continuation = exercisedCount, requestControl = exercisedCount, continuationControl = exercisedCount, othersKept = exercisedCount
            var correctedSeen = 0
            for (index, phrasing) in phrasings.enumerated() {
                for (pairIndex, (first, second)) in pairs.enumerated() {
                    let label = "\(mode.rawValue) #\(index + 1) \(first)→\(second)"
                    let seeded = try seed(phrasing, order: [first, second] + seats.filter { $0 != first && $0 != second })
                    let store = open(seeded.library)
                    defer { store.shutdown() }
                    precondition(store.storageError == nil, "synthetic library opens")
                    await store.start()
                    try await wait("room connects") { !store.connecting && seats.allSatisfy { store.seats[$0]?.state == "connected" } }
                    var proposal: UUID?
                    if mode == .correct {
                        let result = try store.proposeMemoryReplacement(MemoryReplacementRequest(noteID: seeded.phraseID.uuidString, text: correctedText, messageID: seeded.cite.uuidString, appliesTo: nil, kind: nil),
                                                                        roomID: seeded.room, actor: "Claude")
                        proposal = (result["proposalId"] as? String).flatMap(UUID.init(uuidString:))
                        guard proposal != nil else { print("FAIL \(label): no proposal"); failures += 1; continue }
                    }
                    DOIRecorder.reset(); DOIRecorder.holdNext = first
                    store.conversation.recipient = first + "," + second; store.conversation.draft = phrasing.question; store.send()
                    try await wait("\(label): the first teammate's turn is sent") { DOIRecorder.held != nil }
                    guard DOIRecorder.sent.count == 1, DOIRecorder.sent.first?.agent == first, let firstPrompt = DOIRecorder.sent.first?.text else {
                        print("FAIL \(label): \(first) did not speak first, alone (sent: \(DOIRecorder.sent.map(\.agent)))"); failures += 1; continue
                    }
                    // The bug is really exercised: the note is named as left out, beside another.
                    let exercised = namesPhrase(firstPrompt, phrasing) && namesAnother(firstPrompt) && carriesControl(firstPrompt)
                    if exercised { exercisedCount[first]! += 1 } else { print("   \(label): precondition not met") }
                    let presentBefore = otherMarkers.filter { firstPrompt.contains($0) }
                    let note = store.activeProject!.memory!.first { $0.id == seeded.phraseID }!
                    switch mode {
                    case .forget: store.forgetMemory(note, projectID: seeded.project)
                    case .correct:
                        if !store.confirmMemoryProposal(proposal!, projectID: seeded.project, text: correctedText, scope: .general) { print("FAIL \(label): confirm refused: \(store.status)"); failures += 1 }
                    case .outdated: if !store.setOutdated(note, outdated: true, projectID: seeded.project) { print("FAIL \(label): mark outdated refused"); failures += 1 }
                    }
                    try await Task.sleep(for: .milliseconds(150))
                    DOIRecorder.held!.releaseWithSearch()
                    try await wait("\(label): round finishes") { idle(store) && DOIRecorder.sends(second).count >= 1 && DOIRecorder.sends(first).count >= 2 }
                    let next = DOIRecorder.sends(first)[1], secondRequest = DOIRecorder.sends(second)[0]
                    guard next.contains("PROJECT READER RESULT"), next.contains(TeamMemory.header), secondRequest.contains(TeamMemory.header) else {
                        print("FAIL \(label): the continuation or the request carried no Project memory"); failures += 1; continue
                    }
                    if !carriesPhrase(secondRequest, phrasing) { request[second]! += 1 } else { print("   \(label): \(second)'s request still carries the note: \(whereCarried(secondRequest, phrasing))") }
                    if !carriesPhrase(next, phrasing) { continuation[first]! += 1 } else { print("   \(label): \(first)'s continuation still carries the note: \(whereCarried(next, phrasing))") }
                    if carriesControl(secondRequest) { requestControl[second]! += 1 } else { print("   \(label): \(second)'s request lost the untouched note") }
                    if carriesControl(next) { continuationControl[first]! += 1 } else { print("   \(label): \(first)'s continuation lost the untouched note") }
                    let lost = presentBefore.filter { marker in ![secondRequest, next].allSatisfy { $0.contains(marker) } }
                    if lost.isEmpty { othersKept[second]! += 1 } else { print("   \(label): other notes went missing: \(lost)") }
                    if mode == .correct && [secondRequest, next].contains(where: { $0.contains("the teal ring stays inside the circle edge") }) { correctedSeen += 1 }
                    if pairIndex == 0 && (index == 0 || index == 9) {
                        sample("\(mode.rawValue) #\(index + 1): \(first)'s first send, before the change (memory section)", memorySection(firstPrompt))
                        sample("\(mode.rawValue) #\(index + 1): \(second)'s request after the change (memory section)", memorySection(secondRequest))
                        sample("\(mode.rawValue) #\(index + 1): \(first)'s tool continuation after the change (memory section)", memorySection(next))
                    }
                }
            }
            let name = "F3 " + mode.rawValue
            for seat in seats { record(name + " precondition: the note is named as left out for space, beside another left-out note (first send)", seat, exercisedCount[seat]!, phrasings.count) }
            for seat in seats { record(name + ": opening and made-up words absent from the second teammate's whole request", seat, request[seat]!, phrasings.count) }
            for seat in seats { record(name + ": opening and made-up words absent from the first teammate's whole tool continuation", seat, continuation[seat]!, phrasings.count) }
            for seat in seats { record(name + ": untouched note still there (second teammate's request)", seat, requestControl[seat]!, phrasings.count) }
            for seat in seats { record(name + ": untouched note still there (first teammate's continuation)", seat, continuationControl[seat]!, phrasings.count) }
            for seat in seats { record(name + ": every other note there before is still there (both messages)", seat, othersKept[seat]!, phrasings.count) }
            if mode == .correct { print("INFO the corrected wording appeared in \(correctedSeen) of \(phrasings.count * pairs.count) rounds' later messages (allowed, not required)") }
        }

        // MARK: Forget while the round runs in a room working in the background (fix-2 path)
        var backgroundRequest = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) }), backgroundNext = backgroundRequest, backgroundControl = backgroundRequest, backgroundExercised = backgroundRequest
        for (index, phrasing) in phrasings.enumerated() {
            for (first, second) in pairs {
                let label = "background Forget #\(index + 1) \(first)→\(second)"
                let seeded = try seed(phrasing, order: [first, second] + seats.filter { $0 != first && $0 != second }, background: true)
                let store = open(seeded.library)
                defer { store.shutdown() }
                await store.start()
                try await wait("room connects") { !store.connecting && seats.allSatisfy { store.seats[$0]?.state == "connected" } }
                DOIRecorder.reset(); DOIRecorder.holdNext = first
                store.conversation.recipient = first + "," + second; store.conversation.draft = phrasing.question; store.send()
                try await wait("\(label): the first teammate's turn is sent") { DOIRecorder.held != nil }
                guard DOIRecorder.sent.count == 1, let firstPrompt = DOIRecorder.sent.first?.text else { print("FAIL \(label): \(first) did not speak first, alone"); failures += 1; continue }
                if namesPhrase(firstPrompt, phrasing) { backgroundExercised[first]! += 1 }
                guard store.selectConversation(seeded.other), store.conversation.id == seeded.other, store.backgroundRoomActivities.map(\.id) == [seeded.room] else {
                    print("FAIL \(label): the other room did not open while the first worked in the background"); failures += 1; continue
                }
                let note = store.activeProject!.memory!.first { $0.id == seeded.phraseID }!
                store.forgetMemory(note, projectID: seeded.project)
                try await Task.sleep(for: .milliseconds(150))
                DOIRecorder.held!.releaseWithSearch()
                try await wait("\(label): the background round finishes") { store.backgroundRoomActivities.isEmpty && DOIRecorder.sends(second).count >= 1 && DOIRecorder.sends(first).count >= 2 }
                let next = DOIRecorder.sends(first)[1], secondRequest = DOIRecorder.sends(second)[0]
                guard next.contains(TeamMemory.header), secondRequest.contains(TeamMemory.header) else { print("FAIL \(label): no Project memory sent"); failures += 1; continue }
                if !carriesPhrase(secondRequest, phrasing) { backgroundRequest[second]! += 1 } else { print("   \(label): \(second)'s request still carries the note: \(whereCarried(secondRequest, phrasing))") }
                if !carriesPhrase(next, phrasing) { backgroundNext[first]! += 1 } else { print("   \(label): \(first)'s continuation still carries the note: \(whereCarried(next, phrasing))") }
                if carriesControl(secondRequest) && carriesControl(next) { backgroundControl[second]! += 1 } else { print("   \(label): the untouched note went missing") }
                if index == 0 && first == "claude" { sample("Background room Forget #1: \(second)'s request after the change (memory section)", memorySection(secondRequest)) }
            }
        }
        for seat in seats { record("F3 background room: the note is named as left out for space before the Forget (first send)", seat, backgroundExercised[seat]!, phrasings.count) }
        for seat in seats { record("F3 background room Forget: opening and made-up words absent from the second teammate's whole request", seat, backgroundRequest[seat]!, phrasings.count) }
        for seat in seats { record("F3 background room Forget: opening and made-up words absent from the first teammate's whole tool continuation", seat, backgroundNext[seat]!, phrasings.count) }
        for seat in seats { record("F3 background room Forget: untouched note still there (both messages)", seat, backgroundControl[seat]!, phrasings.count) }

        print(failures == 0 ? "DecisionsOmissionIDTests: all required checks passed" : "DecisionsOmissionIDTests: \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
