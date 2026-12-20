import Foundation
import AppKit

// memory-part1 fix-2: a note forgotten, corrected or marked outdated while a round is running must
// not keep travelling by name in the decisions section's "Left out for space" line. Real
// ConversationStore and NativeRoom; scripted Claude and Codex seats that prove a live session and a
// stateless Grok seat, as in MemoryPartOneTests. Every check reads the exact text a seat's
// transport was asked to send. Disposable libraries only. Uses only API that exists at 25a3eb6e,
// so the same checks show the failure there.

@MainActor final class DOFRecorder {
    static var sent: [(agent: String, text: String)] = []
    /// The seat whose next send is held (no reply) until the test releases it.
    static var holdNext: String?
    static var held: DOFSeat?
    static func reset() { sent = []; holdNext = nil; held = nil }
    static func sends(_ agent: String) -> [String] { sent.filter { $0.agent == agent }.map(\.text) }
}

/// Grok's shape: proves nothing about its session, so every turn is sent in full.
@MainActor class DOFSeat: NativeAgentTransport {
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    init(_ agent: String) { self.agent = agent }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        DOFRecorder.sent.append((agent, text))
        if DOFRecorder.holdNext == agent { DOFRecorder.holdNext = nil; DOFRecorder.held = self; return }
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
@MainActor final class DOFSession: DOFSeat, NativeContextRetention {
    var epoch = UUID().uuidString
    var retainedContextEpoch: String? { identity == nil ? nil : epoch }
}

@main struct DecisionsOmissionForgetTests {
    // Nine made-up words: the forgettable note's opening, so its omission title.
    static let phraseWords = ["Vellicor", "quandrim", "osbellow", "tarnquist", "mirrowen", "plaskett", "dunfrey", "olliphant", "greavesby"]
    static var phrase: String { phraseWords.joined(separator: " ") }
    static let scope = "Scope: the welcome card logo animation sequence on first launch (all logos)."
    static var phraseNote: String { phrase + " said the teal ring stays outside the circle edge. " + scope }
    static let controlOpening = "Kestrel rule for the welcome card: logo animation"
    static var controlNote: String { "Kestrel rule for the welcome card: logo animation keeps a 12 px gutter beside the copy block. " + scope }
    /// Six newer notes, so with the two below there are at most eight left out: the omission
    /// line names up to eight, so the phrase is always named rather than counted in "and N more".
    static let fillers = [
        "Brand blue is #1F6FEB at 100 percent, never tinted toward violet on dark backgrounds or in screenshots.",
        "Partner marks keep their own colors; nobody recolors a partner mark to match our palette.",
        "The row holds at most six marks; a seventh partner waits for the next release instead of shrinking the row.",
        "Marks sit on a 44 pt baseline grid with 20 pt between them, centered under the headline text.",
        "Reduce Motion shows every mark at once with no movement, and VoiceOver reads the partner names in row order.",
        "Dark appearance uses the light-on-dark versions supplied by partners, never an automatic inversion.",
    ]
    static let phrasings = [
        "How should the welcome card logo animation work?",
        "What did we decide about the welcome card logos?",
        "Remind me of the logo animation agreements.",
        "Claude, what's settled for the welcome card animation?",
        "Codex, anything I should know before touching the welcome card logos?",
        "Grok, what are the agreements for the logo sequence?",
        "What happens on first launch with the welcome card?",
        "Walk me through the welcome card animation choices.",
        "Which choices cover the logos on the welcome card?",
        "Before we change the logo animation, what's already agreed?",
        "What's our approach for the first launch animation?",
        "Is there anything settled about the welcome card sequence?",
        "Summarize the welcome card logo choices.",
        "I'm about to edit the launch animation. What should I keep?",
        "What did the team settle on for the logos?",
        "List what we agreed for the welcome card.",
        "Any constraints on the logo animation?",
        "How do the welcome card logos come in on first launch?",
        "What are the welcome card animation choices again?",
        "Quick refresher on the logo sequence for the welcome card, please.",
    ]
    /// The corrected wording replaces the made-up opening. It keeps the shared scope sentence, so
    /// only the old note's own words count as changed (DailyPage.restates): the other notes, which
    /// share that sentence, don't read as repeating the corrected note.
    static var correctedText: String { "Welcome card logos: the teal ring stays inside the circle edge. " + scope }
    static let leftOutPrefix = "Left out for space: "

    enum Mode: String, CaseIterable { case forget = "Forget", correct = "correction", outdated = "Mark outdated" }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        let seats = ["claude", "codex", "grok"]
        // Each seat speaks first in one pair and second in another: every seat's request and
        // every seat's continuation are checked, 20 phrasings each.
        let pairs = [("claude", "codex"), ("codex", "grok"), ("grok", "claude")]
        var failures = 0
        func record(_ scenario: String, _ seat: String, _ passed: Int, _ total: Int, required: Bool = true) {
            print("RESULT \(scenario) \(seat) \(passed)/\(total)" + (required ? "" : " (report only)"))
            if required && passed != total { failures += 1 }
        }
        func check(_ ok: Bool, _ label: String) { print((ok ? "PASS " : "FAIL ") + label); if !ok { failures += 1 } }
        func sample(_ title: String, _ text: String) { print("=== SAMPLE BEGIN \(title) ===\n" + text + "\n=== SAMPLE END \(title) ===") }

        let files = FileManager.default
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("DecisionsOmissionForget-" + UUID().uuidString)
        defer { try? files.removeItem(at: root); AgentBriefing.folderOverride = nil; LeanBriefing.fullEveryTurnOverride = nil; UserIdentity.invalidate() }
        let oldGrok = GrokSeat.current
        defer { GrokSeat.activate(oldGrok) }
        LeanBriefing.fullEveryTurnOverride = false
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        var grokPreferences = GrokTeammatePreferences(); grokPreferences.created = true; grokPreferences.name = "Grok"
        let now = Date()

        struct Seeded { var library: URL; var project: UUID; var room: UUID; var other: UUID; var phraseID: UUID; var controlID: UUID; var cite: UUID }
        var made = 0
        /// A fresh disposable library: "My Project", no decisions page, the three seats, a team room,
        /// and enough shared decision notes to overflow the decisions section's 2,000 characters.
        /// `order`: the Project's seat order, which is the order a round's teammates speak in.
        /// `background`: rooms keep working when the user opens another (the Staging setting).
        func seed(order: [String] = seats, background: Bool = false) throws -> Seeded {
            made += 1
            let library = root.appendingPathComponent("library-\(made)", isDirectory: true)
            try files.createDirectory(at: library, withIntermediateDirectories: true)
            var notes: [MemoryNote] = []
            for (index, text) in fillers.enumerated() {
                notes.append(MemoryNote(kind: "decision", text: "Welcome card logos: " + text + " " + scope, author: ReplyScroll.userAuthor,
                                        createdAt: now.addingTimeInterval(-Double(index + 1) * 3_600), claim: .jasonDecision))
            }
            let forgettable = MemoryNote(kind: "decision", text: phraseNote, author: ReplyScroll.userAuthor, createdAt: now.addingTimeInterval(-30 * 3_600), claim: .jasonDecision)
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
            // A second room of the same Project, for the user to open while the first works.
            var other = Conversation(); other.projectID = p.id; other.title = "Other room"; other.recipient = order.joined(separator: ",")
            var workspace = ConversationWorkspace(activeID: room.id, conversations: [room, other], projects: [p], preferences: preferences); workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
            return Seeded(library: library, project: p.id, room: room.id, other: other.id, phraseID: forgettable.id, controlID: control.id, cite: cite.id)
        }
        func open(_ library: URL) -> ConversationStore {
            let env = WorkspaceEnvironment(staging: true, library: library)
            return ConversationStore(directory: library, transportFactory: { agent, _ -> any NativeAgentTransport in
                agent == "grok" ? DOFSeat(agent) : DOFSession(agent)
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
        /// The "Left out for space" lines of a message.
        func leftOut(_ text: String) -> [String] { text.components(separatedBy: "\n").filter { $0.hasPrefix(leftOutPrefix) } }
        /// The Project memory section, as the transport received it.
        func memorySection(_ prompt: String) -> String {
            guard let start = prompt.range(of: TeamMemory.header) else { return "(no Project memory section)" }
            let tail = prompt[start.lowerBound...]
            let ends = ["\nTASK BOARDS AND RECEIPTS", "\nSHARED ROOM HISTORY", "\nNEW IN THIS ROOM", "\n" + LeanBriefing.summaryHeader, "\nPROJECT READER RESULT", "\n[{", "\n[]"]
            let end = ends.compactMap { tail.range(of: $0)?.lowerBound }.min() ?? tail.endIndex
            return String(tail[..<end])
        }
        /// Any of the nine made-up words, anywhere in the message (case ignored).
        func carriesPhrase(_ text: String) -> Bool { let lower = text.lowercased(); return phraseWords.contains { lower.contains($0.lowercased()) } }
        /// The untouched note still travels: named in a "Left out for space" line, or in full.
        func carriesControl(_ text: String) -> Bool { leftOut(text).contains { $0.contains("“" + controlOpening) } || text.contains(controlNote) }

        // MARK: A note changes while a round is running
        for mode in Mode.allCases {
            var exercisedCount = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) })
            var request = exercisedCount, continuation = exercisedCount, requestControl = exercisedCount, continuationControl = exercisedCount, othersKept = exercisedCount
            var refused = 0
            for (index, phrasing) in phrasings.enumerated() {
                for (pairIndex, (first, second)) in pairs.enumerated() {
                    let label = "\(mode.rawValue) #\(index + 1) \(first)→\(second)"
                    let seeded = try seed(order: [first, second] + seats.filter { $0 != first && $0 != second })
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
                    DOFRecorder.reset(); DOFRecorder.holdNext = first
                    store.conversation.recipient = first + "," + second; store.conversation.draft = phrasing; store.send()
                    try await wait("\(label): the first teammate's turn is sent") { DOFRecorder.held != nil }
                    guard DOFRecorder.sent.count == 1, DOFRecorder.sent.first?.agent == first, let firstPrompt = DOFRecorder.sent.first?.text else {
                        print("FAIL \(label): \(first) did not speak first, alone (sent: \(DOFRecorder.sent.map(\.agent)))"); failures += 1; continue
                    }
                    // The bug is really exercised: the phrase names the note in the omission line,
                    // and at least one other note is left out beside it (the untouched control is,
                    // unless it fits in full; either way it is checked below).
                    let namedBefore = leftOut(firstPrompt)
                    // Every other title named before the change (the control's, when it is left out).
                    let otherTitles = namedBefore.flatMap { line in line.components(separatedBy: "“").dropFirst().compactMap { $0.components(separatedBy: "”").first } }.filter { !$0.hasPrefix(phrase) }
                    let exercised = namedBefore.contains { $0.contains("“" + phrase) } && !otherTitles.isEmpty && carriesControl(firstPrompt)
                    if exercised { exercisedCount[first]! += 1 } else { print("   \(label): precondition not met; omission lines: \(namedBefore)") }
                    let note = store.activeProject!.memory!.first { $0.id == seeded.phraseID }!
                    switch mode {
                    case .forget: store.forgetMemory(note, projectID: seeded.project)
                    case .correct:
                        // Settings › Memory's own correction waits for the round to finish; confirming
                        // the user's newer decision does not.
                        if store.supersedeMemory(note, projectID: seeded.project, pageRevision: nil, correction: correctedText, claim: .jasonDecision) == nil { refused += 1 }
                        if !store.confirmMemoryProposal(proposal!, projectID: seeded.project, text: correctedText, scope: .general) { print("FAIL \(label): confirm refused: \(store.status)"); failures += 1 }
                    case .outdated: if !store.setOutdated(note, outdated: true, projectID: seeded.project) { print("FAIL \(label): mark outdated refused"); failures += 1 }
                    }
                    try await Task.sleep(for: .milliseconds(150))
                    DOFRecorder.held!.releaseWithSearch()
                    try await wait("\(label): round finishes") { idle(store) && DOFRecorder.sends(second).count >= 1 && DOFRecorder.sends(first).count >= 2 }
                    let next = DOFRecorder.sends(first)[1], secondRequest = DOFRecorder.sends(second)[0]
                    guard next.contains("PROJECT READER RESULT"), next.contains(TeamMemory.header), secondRequest.contains(TeamMemory.header) else {
                        print("FAIL \(label): the continuation or the request carried no Project memory"); failures += 1; continue
                    }
                    if !carriesPhrase(secondRequest) { request[second]! += 1 } else { print("   \(label): \(second)'s request still carries the phrase: \(leftOut(secondRequest))") }
                    if !carriesPhrase(next) { continuation[first]! += 1 } else { print("   \(label): \(first)'s continuation still carries the phrase: \(leftOut(next))") }
                    if carriesControl(secondRequest) { requestControl[second]! += 1 } else { print("   \(label): \(second)'s request lost the untouched note: \(leftOut(secondRequest))") }
                    if carriesControl(next) { continuationControl[first]! += 1 } else { print("   \(label): \(first)'s continuation lost the untouched note: \(leftOut(next))") }
                    let keptAll = [secondRequest, next].allSatisfy { text in otherTitles.allSatisfy { title in leftOut(text).contains { $0.contains("“" + title + "”") } } }
                    if keptAll { othersKept[second]! += 1 } else { print("   \(label): another left-out title went missing") }
                    if index == 0 && pairIndex == 0 {
                        sample("\(mode.rawValue): \(first)'s first send, before the change (memory section)", memorySection(firstPrompt))
                        sample("\(mode.rawValue): \(second)'s request after the change (memory section)", memorySection(secondRequest))
                        sample("\(mode.rawValue): \(first)'s tool continuation after the change (memory section)", memorySection(next))
                    }
                }
            }
            let name = "F2 " + mode.rawValue
            for seat in seats { record(name + " precondition: the phrase names the note in Left out for space, beside another left-out note (first send)", seat, exercisedCount[seat]!, phrasings.count) }
            for seat in seats { record(name + ": phrase absent from the second teammate's whole request", seat, request[seat]!, phrasings.count) }
            for seat in seats { record(name + ": phrase absent from the first teammate's whole tool continuation", seat, continuation[seat]!, phrasings.count) }
            for seat in seats { record(name + ": untouched note still named or in full (second teammate's request)", seat, requestControl[seat]!, phrasings.count) }
            for seat in seats { record(name + ": untouched note still named or in full (first teammate's continuation)", seat, continuationControl[seat]!, phrasings.count) }
            for seat in seats { record(name + ": every other left-out title still named (both messages)", seat, othersKept[seat]!, phrasings.count) }
            if mode == .correct { print("INFO Settings › Memory's correction was refused mid-round in \(refused) of \(phrasings.count * pairs.count) rounds (it waits for replies to finish)") }
        }

        // MARK: Forget while the round runs in a room working in the background
        // The user opens another room of the same Project while the first works, then forgets the
        // note: the working room's later sends must not carry it either.
        var backgroundRequest = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) }), backgroundNext = backgroundRequest, backgroundControl = backgroundRequest, backgroundExercised = backgroundRequest
        for (index, phrasing) in phrasings.enumerated() {
            for (first, second) in pairs {
                let label = "background Forget #\(index + 1) \(first)→\(second)"
                let seeded = try seed(order: [first, second] + seats.filter { $0 != first && $0 != second }, background: true)
                let store = open(seeded.library)
                defer { store.shutdown() }
                await store.start()
                try await wait("room connects") { !store.connecting && seats.allSatisfy { store.seats[$0]?.state == "connected" } }
                DOFRecorder.reset(); DOFRecorder.holdNext = first
                store.conversation.recipient = first + "," + second; store.conversation.draft = phrasing; store.send()
                try await wait("\(label): the first teammate's turn is sent") { DOFRecorder.held != nil }
                guard DOFRecorder.sent.count == 1, let firstPrompt = DOFRecorder.sent.first?.text else { print("FAIL \(label): \(first) did not speak first, alone"); failures += 1; continue }
                if leftOut(firstPrompt).contains(where: { $0.contains("“" + phrase) }) { backgroundExercised[first]! += 1 }
                guard store.selectConversation(seeded.other), store.conversation.id == seeded.other, store.backgroundRoomActivities.map(\.id) == [seeded.room] else {
                    print("FAIL \(label): the other room did not open while the first worked in the background"); failures += 1; continue
                }
                let note = store.activeProject!.memory!.first { $0.id == seeded.phraseID }!
                store.forgetMemory(note, projectID: seeded.project)
                try await Task.sleep(for: .milliseconds(150))
                DOFRecorder.held!.releaseWithSearch()
                try await wait("\(label): the background round finishes") { store.backgroundRoomActivities.isEmpty && DOFRecorder.sends(second).count >= 1 && DOFRecorder.sends(first).count >= 2 }
                let next = DOFRecorder.sends(first)[1], secondRequest = DOFRecorder.sends(second)[0]
                guard next.contains(TeamMemory.header), secondRequest.contains(TeamMemory.header) else { print("FAIL \(label): no Project memory sent"); failures += 1; continue }
                if !carriesPhrase(secondRequest) { backgroundRequest[second]! += 1 } else { print("   \(label): \(second)'s request still carries the phrase") }
                if !carriesPhrase(next) { backgroundNext[first]! += 1 } else { print("   \(label): \(first)'s continuation still carries the phrase") }
                if carriesControl(secondRequest) && carriesControl(next) { backgroundControl[second]! += 1 } else { print("   \(label): the untouched note went missing") }
                if index == 0 && first == "claude" { sample("Background room Forget: \(second)'s request after the change (memory section)", memorySection(secondRequest)) }
            }
        }
        for seat in seats { record("F2 background room: phrase named in Left out for space before the Forget (first send)", seat, backgroundExercised[seat]!, phrasings.count) }
        for seat in seats { record("F2 background room Forget: phrase absent from the second teammate's whole request", seat, backgroundRequest[seat]!, phrasings.count) }
        for seat in seats { record("F2 background room Forget: phrase absent from the first teammate's whole tool continuation", seat, backgroundNext[seat]!, phrasings.count) }
        for seat in seats { record("F2 background room Forget: untouched note still named or in full (both messages)", seat, backgroundControl[seat]!, phrasings.count) }

        // MARK: Forget between Send and dispatch
        // Send chooses the message's memory at once, but hands it to the room only after the
        // message is saved. A Forget in between (here: in the same main-actor step as Send, so
        // before the save finishes) reaches a room with no turn yet to edit.
        var windowExercised = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) }), window = windowExercised, windowControl = windowExercised
        for (index, phrasing) in phrasings.enumerated() {
            let seeded = try seed()
            let store = open(seeded.library)
            defer { store.shutdown() }
            await store.start()
            try await wait("room connects") { !store.connecting && seats.allSatisfy { store.seats[$0]?.state == "connected" } }
            DOFRecorder.reset()
            let chosen = store.memorySelection(query: phrasing).text
            let exercised = leftOut(chosen).contains { $0.contains("“" + phrase) }
            store.conversation.recipient = seats.joined(separator: ","); store.conversation.draft = phrasing; store.send()
            let note = store.activeProject!.memory!.first { $0.id == seeded.phraseID }!
            store.forgetMemory(note, projectID: seeded.project)
            try await wait("save-window round") { idle(store) && seats.allSatisfy { !DOFRecorder.sends($0).isEmpty } }
            for seat in seats {
                let text = DOFRecorder.sends(seat)[0]
                if exercised { windowExercised[seat]! += 1 }
                if !carriesPhrase(text) { window[seat]! += 1 } else { print("   save window #\(index + 1): \(seat) still carries the phrase: \(leftOut(text))") }
                if carriesControl(text) { windowControl[seat]! += 1 } else { print("   save window #\(index + 1): \(seat) lost the untouched note") }
            }
            if index == 0, let claude = DOFRecorder.sends("claude").first { sample("Forget between Send and dispatch: claude's request (memory section)", memorySection(claude)) }
        }
        for seat in seats { record("F2 Forget between Send and dispatch: phrase named in the memory chosen at Send", seat, windowExercised[seat]!, phrasings.count) }
        for seat in seats { record("F2 Forget between Send and dispatch: phrase absent from the whole request", seat, window[seat]!, phrasings.count) }
        for seat in seats { record("F2 Forget between Send and dispatch: untouched note still named or in full", seat, windowControl[seat]!, phrasings.count) }

        // MARK: Settings › Memory's correction, made once the round has finished
        var fresh = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) }), freshControl = fresh
        for (index, phrasing) in phrasings.enumerated() {
            let seeded = try seed()
            let store = open(seeded.library)
            defer { store.shutdown() }
            await store.start()
            try await wait("room connects") { !store.connecting && seats.allSatisfy { store.seats[$0]?.state == "connected" } }
            DOFRecorder.reset()
            store.conversation.recipient = seats.joined(separator: ","); store.conversation.draft = "Morning. Back to the welcome card."; store.send()
            try await wait("warm-up") { idle(store) && seats.allSatisfy { !DOFRecorder.sends($0).isEmpty } }
            let note = store.activeProject!.memory!.first { $0.id == seeded.phraseID }!
            let record = store.activeProject!.library!.first { $0.id == note.id && ProjectMemory.isRecord($0) }
            guard store.supersedeMemory(note, projectID: seeded.project, pageRevision: record?.revision, correction: correctedText, claim: .jasonDecision) != nil else {
                print("FAIL settings correction #\(index + 1) refused: \(store.status)"); failures += 1; continue
            }
            DOFRecorder.reset()
            store.conversation.recipient = seats.joined(separator: ","); store.conversation.draft = phrasing; store.send()
            try await wait("after the correction") { idle(store) && seats.allSatisfy { !DOFRecorder.sends($0).isEmpty } }
            for seat in seats {
                let text = DOFRecorder.sends(seat)[0]
                if !carriesPhrase(text) { fresh[seat]! += 1 } else { print("   settings correction #\(index + 1): \(seat) still carries the phrase") }
                if carriesControl(text) { freshControl[seat]! += 1 } else { print("   settings correction #\(index + 1): \(seat) lost the untouched note: \(leftOut(text))") }
            }
            if index == 0, let claude = DOFRecorder.sends("claude").first { sample("Settings correction after the round: claude's next request (memory section)", memorySection(claude)) }
        }
        for seat in seats { record("F2 Settings correction after the round: phrase absent from the next request", seat, fresh[seat]!, phrasings.count) }
        for seat in seats { record("F2 Settings correction after the round: untouched note still named or in full", seat, freshControl[seat]!, phrasings.count) }

        print(failures == 0 ? "DecisionsOmissionForgetTests: all required checks passed" : "DecisionsOmissionForgetTests: \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
