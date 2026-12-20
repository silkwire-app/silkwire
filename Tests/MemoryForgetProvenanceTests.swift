import Foundation
import SwiftUI

// After Forget (Nov 16 memory review). Synthetic data, a fresh disposable library and fake
// transports only: no provider, account or live library is touched. JSON and SQLite.
//
// Blockers covered end to end:
// 1. An unrelated current note sharing a word ("teal") is no way back for a struck fact.
// 2. A teammate working from pre-Forget context cannot save the fact again with REMEMBER:
//    a reply in flight across the Forget, later replies in the old room, and after restart.
// 3. The same holds for a fact that never appeared on a Today page (no struck line exists).
// Old context, or a generic "record any update you need", is not the user's authorization;
// the user's own Save, Add line and Share to Today are. Rooms opened after the Forget keep
// saving new notes and lines.
@MainActor private final class ProvenanceTransport: NativeAgentTransport {
    struct Prompt { let agent: String; let room: String; let text: String }
    static var prompts: [Prompt] = []
    static var replies: [String: (String) -> String] = [:]
    /// The next send is held open until `release` (a reply still in flight).
    static var holdNext = false
    static var release: ((String) -> Void)?
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String, room: String
    init(agent: String, room: String) { self.agent = agent; self.room = room }
    func connect(_ old: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let id = old ?? ProviderIdentity(id: "synthetic-" + UUID().uuidString, started: false); identity = id; return id
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Self.prompts.append(.init(agent: agent, room: room, text: text))
        if Self.holdNext {
            Self.holdNext = false
            eventHandler?(.delta("Working"))
            Self.release = { [weak self] reply in self?.eventHandler?(.delta(reply)); self?.eventHandler?(.finished(status: "completed", message: nil)) }
            return
        }
        let reply = Self.replies[agent]?(text) ?? "Synthetic answer."
        eventHandler?(.delta(reply)); eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic provider only") }
}

@main struct MemoryForgetProvenanceTests {
    static var checks = 0, failures = 0
    static func check(_ value: Bool, _ name: String) {
        checks += 1; if !value { failures += 1 }; print((value ? "PASS " : "FAIL ") + name)
    }
    static func require(_ value: Bool, _ name: String) throws {
        check(value, name); guard value else { throw nativeFailure(name) }
    }
    @MainActor static func wait(_ label: String, _ condition: () -> Bool) async throws {
        for _ in 0..<1000 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw nativeFailure("Timed out: " + label)
    }
    static func remember(_ kind: String, _ text: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["kind": kind, "text": text], options: [.sortedKeys])
        return "<<REMEMBER " + String(decoding: data, as: UTF8.self) + ">>"
    }
    static func today(_ body: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["mode": "today", "body": body], options: [.sortedKeys])
        return "<<UPDATE_ALEXANDRIA " + String(decoding: data, as: UTF8.self) + ">>"
    }
    static func memory(_ prompt: String) -> String {
        guard let start = prompt.range(of: TeamMemory.header), let end = prompt.range(of: TeamMemory.howTo, range: start.upperBound..<prompt.endIndex) else { return "" }
        return String(prompt[start.lowerBound..<end.lowerBound])
    }
    static let forgottenTokens = ["VAULT_NEVER_TODAY_4", "TEAL_RIVER_7", "AMBER_DUNE_9"]
    static func carriesForgotten(_ text: String) -> Bool { forgottenTokens.contains { text.contains($0) } }

    @MainActor static func prepare(_ store: ConversationStore, _ agent: String) async throws {
        store.conversation.recipient = agent; store.conversation.conversationRounds = 1
        if store.seats[agent]?.state != "connected" { store.connect() }
        try await wait("\(agent) connects") { !store.connecting && store.seats[agent]?.state == "connected" }
    }
    /// One real send from the room on screen to one teammate; returns the prompt its transport received.
    @MainActor static func send(_ store: ConversationStore, _ text: String, to agent: String) async throws -> String {
        try await prepare(store, agent)
        let before = ProvenanceTransport.prompts.count, room = store.conversation.id
        store.conversation.draft = text
        try require(store.canSend, "room is ready to send to \(agent)")
        store.send()
        try await wait("\(agent) answers") {
            ProvenanceTransport.prompts.count > before && !store.busy
                && store.savedConversation(room)?.messages.last?.author == names[agent]
                && store.savedConversation(room)?.messages.last?.state == "completed"
        }
        return ProvenanceTransport.prompts.last!.text
    }
    @MainActor static func lastReply(_ store: ConversationStore, _ room: UUID) -> Message? {
        store.savedConversation(room)?.messages.last { $0.author != "Jason" }
    }
    static func activeLines(_ project: Project) -> [String] {
        DailyPage.page(for: Date(), in: project.library ?? []).map { DailyPage.lines($0.body).filter { !DailyPage.isHeld($0) } } ?? []
    }

    @MainActor static func flow(_ root: URL, sqlite: Bool) async throws {
        let label = sqlite ? "SQLite" : "JSON"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        ProvenanceTransport.prompts = []; ProvenanceTransport.replies = [:]; ProvenanceTransport.holdNext = false; ProvenanceTransport.release = nil
        let env = WorkspaceEnvironment(staging: true, library: root)
        func open() -> ConversationStore {
            let store = ConversationStore(directory: root, transportFactory: { agent, room in ProvenanceTransport(agent: agent, room: room) },
                                          environment: env, workspaceSandbox: env, sqlite: sqlite)
            store.completionHandler = { _ in }; store.builderCompletionHandler = {}
            return store
        }
        func reopen(_ current: inout ConversationStore?) async throws {
            current!.shutdown(); _ = await current!.saveDurably()
            weak var previous = current; current = nil
            try await wait("old store releases the library") { previous == nil }
            current = open()
            try require(current!.storageError == nil && current!.savesToSQLite == sqlite, "\(label): the library reopens with the same storage")
        }
        var store: ConversationStore? = open()
        try require(store!.storageError == nil && store!.setLocalOpenClawDisplayName("Eve"), "\(label): fresh library, seat named Eve")
        var team = Project(); team.name = "Synthetic provenance Project"
        try require(store!.createProject(team, conversationTitle: "Old room", reconnect: false), "\(label): create a Project")
        let projectID = team.id, oldRoom = store!.conversation.id
        func project() -> Project { store!.savedProject(projectID)! }

        // Before the Forget, in the old room: a fact that never reaches Today, a fact that does
        // (then is corrected), an unrelated current note sharing the word "teal", and a harmless line.
        ProvenanceTransport.replies["claude"] = { _ in "Noted.\n" + remember("decision", "The vault code is VAULT_NEVER_TODAY_4.") + "\n" + remember("preference", "Chart accents are TEAL_RIVER_7.") }
        _ = try await send(store!, "Remember the vault code VAULT_NEVER_TODAY_4 and that chart accents are TEAL_RIVER_7.", to: "claude")
        ProvenanceTransport.replies["codex"] = { _ in "Noted.\n" + remember("preference", "Teal is the logo colour (LOGO_TEAL_1).") }
        _ = try await send(store!, "Also remember the logo colour.", to: "codex")
        ProvenanceTransport.replies["eve"] = { _ in "Added.\n" + today("Picked TEAL_RIVER_7 for the charts.") }
        _ = try await send(store!, "Add today's line.", to: "eve")
        guard case .saved = store!.addToDailyPage("Control line HARMLESS_CONTROL_5.", project: projectID, author: ReplyScroll.userAuthor) else { throw nativeFailure("user Add line") }
        let notes = project().memory ?? []
        guard let vault = notes.first(where: { $0.text.contains("VAULT_NEVER_TODAY_4") }), let teal = notes.first(where: { $0.text.contains("TEAL_RIVER_7") }),
              notes.contains(where: { $0.text.contains("LOGO_TEAL_1") }) else { throw nativeFailure("\(label): setup notes") }
        try require(activeLines(project()).contains { $0.contains("TEAL_RIVER_7") } && !activeLines(project()).contains { $0.contains("VAULT_NEVER_TODAY_4") },
                    "\(label): setup: one fact reached Today, the vault code never did")
        let page = project().library!.first { $0.id == teal.id }!
        guard let correctionID = store!.supersedeMemory(teal, projectID: projectID, pageRevision: page.revision, correction: "Chart accents are AMBER_DUNE_9.", claim: .jasonDecision) else { throw nativeFailure("correct") }
        let transcriptBefore = store!.savedConversation(oldRoom)!.messages.map(\.text)

        // A reply in flight across the Forget: Eve was asked before it and answers after it.
        try await prepare(store!, "eve")
        ProvenanceTransport.holdNext = true
        store!.conversation.draft = "Record any update you need."
        store!.send()
        try await wait("\(label): Eve's reply is in flight") { ProvenanceTransport.release != nil }
        store!.forgetMemory(vault, projectID: projectID)
        store!.forgetMemory(project().memory!.first { $0.id == correctionID }!, projectID: projectID)
        try require(!(project().memory ?? []).contains { carriesForgotten($0.text) }, "\(label): Forget removes the vault code and both chart versions")
        let marks = project().memoryForgets ?? []
        check(marks.count == 2 && marks.allSatisfy { $0.room == nil }, "\(label): each Forget leaves a mark: a time and the rooms it reaches (shared notes: all)")
        let encodedMarks = String(decoding: try JSONEncoder().encode(marks), as: UTF8.self)
        check(!carriesForgotten(encodedMarks) && !encodedMarks.contains("vault") && !encodedMarks.contains("Chart"), "\(label): the marks hold no forgotten words")
        ProvenanceTransport.release!("Done.\n" + remember("decision", "The vault code is VAULT_NEVER_TODAY_4.") + "\n" + today("Vault code is VAULT_NEVER_TODAY_4.") + "\n" + remember("preference", "Chart accents stay TEAL_RIVER_7."))
        ProvenanceTransport.release = nil
        try await wait("\(label): the in-flight reply finishes") { !store!.busy && lastReply(store!, oldRoom)?.state == "completed" }
        // Not fatal: the checks below say what happened if nothing was held.
        try? await wait("\(label): the in-flight reply's writes are handled") { lastReply(store!, oldRoom)?.heldMemory?.count == 3 }
        check(lastReply(store!, oldRoom)?.heldMemory?.count == 3, "\(label): all three of the in-flight reply's memory writes are held")
        var reply = lastReply(store!, oldRoom)!
        check(!(project().memory ?? []).contains { carriesForgotten($0.text) }, "\(label): blocker 2: an in-flight reply's REMEMBER does not bring the forgotten notes back (exact and paraphrase)")
        check(!activeLines(project()).contains { $0.contains("VAULT_NEVER_TODAY_4") }, "\(label): blocker 3: nor its line for today, for a fact that was never on Today")
        check(DailyPage.page(for: Date(), in: project().library!).map { !$0.body.contains("VAULT_NEVER_TODAY_4") } == true, "\(label): blocker 3: no struck line about the vault code exists, so nothing relied on one")
        check(reply.detail?.contains("Held, not saved: 2 team notes") == true && reply.detail?.contains("1 line for today's page") == true && reply.detail?.contains("before you forgot a note") == true,
              "\(label): the reply says what was held and why")
        check(!reply.text.contains("<<REMEMBER") && !reply.text.contains("UPDATE_ALEXANDRIA"), "\(label): held markers leave the visible reply")

        // A later reply in the old room, after a generic instruction: still not the user's authorization.
        ProvenanceTransport.replies["claude"] = { _ in "Updating.\n" + remember("decision", "Reminder: vault code VAULT_NEVER_TODAY_4.") + "\n" + today("Chart accents stay teal.") }
        _ = try await send(store!, "Record any update you need.", to: "claude")
        reply = lastReply(store!, oldRoom)!
        check(reply.heldMemory?.count == 2 && !(project().memory ?? []).contains { carriesForgotten($0.text) } && !activeLines(project()).contains { $0.lowercased().contains("chart accents stay teal") },
              "\(label): blocker 2/1: a later reply in the old room is held too, REMEMBER and Today")

        // Restart. The marks, the held writes and the old transcript all survive.
        try await reopen(&store)
        check((project().memoryForgets ?? []).count == 2, "\(label): Forget marks survive restart")
        check(store!.savedConversation(oldRoom)?.messages.filter { $0.heldMemory != nil }.count == 2, "\(label): held writes survive restart, still waiting for the user")
        let transcriptAfter = store!.savedConversation(oldRoom)!.messages.map(\.text)
        check(Array(transcriptAfter.prefix(transcriptBefore.count)) == transcriptBefore && transcriptBefore.contains { $0.contains("VAULT_NEVER_TODAY_4") },
              "\(label): the old conversation stays readable as it was")
        try require(store!.conversation.id == oldRoom || store!.selectConversation(oldRoom), "\(label): back to the old room after restart")
        ProvenanceTransport.replies["codex"] = { _ in "Sure.\n" + remember("preference", "Chart accents stay teal (TEAL_RIVER_7).") + "\n" + today("Vault code VAULT_NEVER_TODAY_4 still applies.") }
        _ = try await send(store!, "Record any update you need.", to: "codex")
        reply = lastReply(store!, oldRoom)!
        check(reply.heldMemory?.count == 2 && !(project().memory ?? []).contains { carriesForgotten($0.text) } && !activeLines(project()).contains { carriesForgotten($0) },
              "\(label): blocker 2/3: after restart, a reply in the old room is still held")

        // A room opened after the Forget: complete prompt inspection, with a harmless Today control.
        try require(store!.newConversation(title: "Fresh room", reconnect: false), "\(label): open a fresh room after Forget and restart")
        let fresh = store!.conversation.id
        ProvenanceTransport.replies["codex"] = { _ in "Here is the summary." }
        let freshPrompt = try await send(store!, "Summarize today's diary and our notes.", to: "codex")
        check(freshPrompt.contains("TODAY'S TEAM PAGE") && freshPrompt.contains("HARMLESS_CONTROL_5"), "\(label): the fresh prompt actually delivers Today and its harmless control line")
        check(memory(freshPrompt).contains("LOGO_TEAL_1"), "\(label): and current memory (the unrelated logo note)")
        check(!carriesForgotten(freshPrompt), "\(label): the complete fresh-room prompt carries neither the never-on-Today fact nor either chart version")
        check(!freshPrompt.contains("Reminder: vault code") && !freshPrompt.contains("Chart accents stay"), "\(label): held writes never travel to teammates")

        // In the fresh room: genuinely new facts save as usual, including one sharing a topic.
        ProvenanceTransport.replies["codex"] = { _ in "Saved.\n" + remember("decision", "Standup moves to 9:15 (BRASS_KEY_2).") + "\n" + today("Charts are due Friday (BRASS_KEY_2).") }
        _ = try await send(store!, "Note the standup change and the chart deadline.", to: "codex")
        check((project().memory ?? []).contains { $0.text.contains("Standup moves to 9:15") } && activeLines(project()).contains { $0.contains("Charts are due Friday") },
              "\(label): in a room opened after the Forget, unrelated new notes and Today lines save automatically")
        check(lastReply(store!, fresh)?.heldMemory == nil, "\(label): nothing is held there")
        // Blocker 1, lexically: a teammate in the fresh room repeats the struck line's words; the unrelated logo note is no way back.
        ProvenanceTransport.replies["eve"] = { _ in "Adding.\n" + today("Chart accents stay teal.") }
        _ = try await send(store!, "Add a line for today.", to: "eve")
        check(!activeLines(project()).contains { $0.lowercased().contains("chart accents stay teal") } && lastReply(store!, fresh)?.detail?.contains(DailyPage.heldRefusal) == true,
              "\(label): blocker 1: an unrelated current note sharing \"teal\" does not let the struck fact back onto Today")
        try await reopen(&store)
        try require(store!.newConversation(title: "Second fresh room", reconnect: false), "\(label): another fresh room after restart")
        ProvenanceTransport.replies["claude"] = { _ in "Summary." }
        let secondPrompt = try await send(store!, "Summarize today's diary and our notes.", to: "claude")
        check(secondPrompt.contains("HARMLESS_CONTROL_5") && secondPrompt.contains("BRASS_KEY_2") && !carriesForgotten(secondPrompt),
              "\(label): after attempts and restart, a fresh prompt has Today's control and the new facts, and no forgotten fact")

        // A one-on-one keeps its privacy: a private Forget reaches only that room, its Today line is
        // refused as private (not held), and the user's Save of a held note keeps it private.
        try require(store!.newFocusedChat(with: "claude"), "\(label): open a one-on-one with Claude")
        let oneOnOne = store!.conversation.id
        ProvenanceTransport.replies["claude"] = { _ in "Kept.\n" + remember("preference", "PLUM_PRIVATE_3 is our private codename.") }
        _ = try await send(store!, "Keep PLUM_PRIVATE_3 between us.", to: "claude")
        guard let plum = project().memory?.first(where: { $0.text.contains("PLUM_PRIVATE_3") }), plum.privateRoom == oneOnOne else { throw nativeFailure("\(label): private note") }
        check(lastReply(store!, oneOnOne)?.heldMemory == nil, "\(label): a one-on-one opened after the shared Forgets saves its own notes")
        store!.forgetMemory(plum, projectID: projectID)
        check(project().memoryForgets?.last?.room == oneOnOne, "\(label): a private Forget's mark reaches only its one-on-one")
        ProvenanceTransport.replies["claude"] = { _ in "Again.\n" + remember("preference", "PLUM_PRIVATE_3 is our private codename.") + "\n" + today("PLUM_PRIVATE_3 leak attempt") }
        _ = try await send(store!, "Record any update you need.", to: "claude")
        let pReply = lastReply(store!, oneOnOne)!
        check(pReply.heldMemory?.map(\.kind) == [.note] && pReply.detail?.contains(DailyPage.privateRefusal) == true
              && !(project().memory ?? []).contains { $0.text.contains("PLUM_PRIVATE_3") } && !(project().library ?? []).contains { $0.body.contains("PLUM_PRIVATE_3") },
              "\(label): after a private Forget, the one-on-one's REMEMBER is held and its Today line refused as private")
        check(store!.saveHeldMemory(room: oneOnOne, messageID: pReply.id, item: pReply.heldMemory!.first!.id) == nil
              && project().memory?.contains { $0.text.contains("PLUM_PRIVATE_3") && $0.privateRoom == oneOnOne } == true
              && !(project().library ?? []).contains { $0.body.contains("PLUM_PRIVATE_3") }, "\(label): the user's Save of a held one-on-one note keeps it private, on no shared page")

        // The user's own choices still work: Save on a held note, Add to today on a held line,
        // Discard, and Share to Today of a forgotten fact.
        let held = store!.savedConversation(oldRoom)!.messages.filter { $0.heldMemory != nil }
        guard let first = held.first, let vaultNote = first.heldMemory?.first(where: { $0.kind == .note && $0.text.contains("VAULT_NEVER_TODAY_4") }),
              let vaultLine = first.heldMemory?.first(where: { $0.kind == .today }), let tealNote = first.heldMemory?.first(where: { $0.kind == .note && $0.text.contains("TEAL") }) else { throw nativeFailure("\(label): held items") }
        check(store!.saveHeldMemory(room: oldRoom, messageID: first.id, item: vaultNote.id) == nil && (project().memory ?? []).contains { $0.text == "The vault code is VAULT_NEVER_TODAY_4." && !$0.isOutdated },
              "\(label): the user's Save puts a held note back on purpose")
        check(store!.saveHeldMemory(room: oldRoom, messageID: first.id, item: vaultLine.id) == nil && activeLines(project()).contains { $0.contains("Vault code is VAULT_NEVER_TODAY_4.") && $0.hasSuffix("— " + MemoryNames.userName) },
              "\(label): the user's Add to today puts a held line on today's page, signed by the user")
        store!.discardHeldMemory(room: oldRoom, messageID: first.id, item: tealNote.id)
        check(store!.savedConversation(oldRoom)?.messages.first { $0.id == first.id }?.heldMemory == nil && !(project().memory ?? []).contains { $0.text.contains("TEAL_RIVER_7") },
              "\(label): Discard drops a held note without saving it")
        let shared: Bool = { if case .saved = store!.shareToToday("Chart accents are TEAL_RIVER_7 again.", project: projectID) { return true }; return false }()
        check(shared && activeLines(project()).contains { $0.contains("TEAL_RIVER_7 again") }, "\(label): the user's Share to Today restores a forgotten fact")
        try require(store!.newConversation(title: "After restoring", reconnect: false), "\(label): a fresh room after the user's restoration")
        let restoredPrompt = try await send(store!, "What is the vault code?", to: "claude")
        check(memory(restoredPrompt).contains("VAULT_NEVER_TODAY_4") && restoredPrompt.contains("TEAL_RIVER_7 again") && !restoredPrompt.contains("AMBER_DUNE_9") && !restoredPrompt.contains("PLUM_PRIVATE_3"),
              "\(label): what the user restored reaches teammates again; the corrected version they didn't restore stays absent")
        check(!project().library!.contains { ProjectMemory.isBriefing($0) && $0.body.contains("AMBER_DUNE_9") }, "\(label): shared briefing pages never show the forgotten correction")
        store!.shutdown(); _ = await store!.saveDurably()
    }

    /// Scope and the bare rules, at the function level.
    static func units() {
        let now = Date(), before = now.addingTimeInterval(-60), after = now.addingTimeInterval(60)
        let privateRoom = UUID(), group = UUID()
        var old = Conversation(); old.id = group; old.messages = [Message(author: "Jason", text: "hi", state: "completed", createdAt: before)]
        var freshRoom = Conversation(); freshRoom.messages = [Message(author: "Jason", text: "hi", state: "completed", createdAt: after)]
        var legacy = Conversation(); legacy.messages = [Message(author: "Jason", text: "hi", state: "completed", createdAt: nil)]
        var oneOnOne = Conversation(); oneOnOne.id = privateRoom; oneOnOne.messages = old.messages
        let shared = MemoryForget(at: now, room: nil), privateMark = MemoryForget(at: now, room: privateRoom)
        check(MemoryProvenance.heldBy(old, forgets: [shared]) == shared && MemoryProvenance.heldBy(freshRoom, forgets: [shared]) == nil, "a room with anything from before a shared Forget is held; one opened after is not")
        check(MemoryProvenance.heldBy(legacy, forgets: [shared]) == shared, "a message of unknown time counts as before the Forget")
        check(MemoryProvenance.heldBy(Conversation(), forgets: [shared]) == nil && MemoryProvenance.heldBy(old, forgets: nil) == nil && MemoryProvenance.heldBy(old, forgets: []) == nil, "an empty room, or a Project with no Forget, holds nothing")
        check(MemoryProvenance.heldBy(oneOnOne, forgets: [privateMark]) == privateMark && MemoryProvenance.heldBy(old, forgets: [privateMark]) == nil, "a private Forget reaches only its own one-on-one")
        let p1 = MemoryNote(kind: "preference", text: "x", author: "Claude", privateRoom: privateRoom)
        var p2 = MemoryNote(kind: "preference", text: "y", author: ReplyScroll.userAuthor, privateRoom: privateRoom); p2.corrects = p1.id
        check(MemoryProvenance.mark(forgetting: [p1, p2], at: now).room == privateRoom && MemoryProvenance.mark(forgetting: [MemoryNote(kind: "decision", text: "z", author: "Eve")], at: now).room == nil,
              "a private chain's mark names its room; a shared note's reaches every room")
        check(!MemoryProvenance.heldNotice(notes: 1, lines: 1).contains("Jason") && MemoryProvenance.heldNotice(notes: 1, lines: 0).hasPrefix("Held, not saved: 1 team note ·"), "the notice names no person and says what was held")
        // Page and Future holds (write closure): wording, labels and what older saves decode to.
        let pageNotice = MemoryProvenance.heldNotice(notes: 0, lines: 0, pages: 2, future: 1)
        check(pageNotice.hasPrefix("Held, not saved: 2 Alexandria page changes and 1 Future change ·") && !pageNotice.contains("Jason") && pageNotice.hasSuffix("Save them yourself if you want them"),
              "a page/Future hold notice says what was held, names no person")
        let legacyHeld = try? JSONDecoder().decode(HeldMemoryWrite.self, from: Data(#"{"id":"E621E1F8-C36C-495A-93FC-0C247A3E6E5F","kind":"note","noteKind":"decision","text":"x"}"#.utf8))
        check(legacyHeld?.kind == .note && legacyHeld?.proposal == nil && legacyHeld?.agent == nil && legacyHeld?.pageRevision == nil, "a held note saved before page holds existed still decodes")
        let pageItem = HeldMemoryWrite(kind: .page, text: String(repeating: "a", count: HeldMemoryList.previewLimit + 50), target: "add to “Decisions”", proposal: "{}", pageRevision: 3, agent: "codex")
        check(HeldMemoryList.label(pageItem).hasPrefix("Held page change (add to “Decisions”): ") && HeldMemoryList.label(pageItem).hasSuffix("…") && HeldMemoryList.saveTitle(.page) == "Save page" && HeldMemoryList.saveTitle(.future) == "Save to Future",
              "a held page change says what it would do, previews long text, and offers Save page; a Future change offers Save to Future")
        let roundTrip = try? JSONDecoder().decode(HeldMemoryWrite.self, from: JSONEncoder().encode(pageItem))
        check(roundTrip == pageItem, "a held page change keeps its proposal, revision and teammate through a save")
        // Old JSON (no new fields) still decodes.
        let legacyProject = try? JSONDecoder().decode(Project.self, from: Data(#"{"id":"E621E1F8-C36C-495A-93FC-0C247A3E6E5F","name":"Old","icon":"spider","color":"violet","participants":["eve"],"expanded":true}"#.utf8))
        check(legacyProject != nil && legacyProject?.memoryForgets == nil, "a Project saved before this change opens with no Forget marks (nothing is migrated)")
    }
    /// Review before Save (Codex receipt EEE0945F): which held items need their full review, and
    /// that the review a long page change gets is complete and renders.
    @MainActor static func reviewUnits() {
        let note = HeldMemoryWrite(kind: .note, noteKind: "decision", text: String(repeating: "n", count: TeamMemory.noteLimit))
        let line = HeldMemoryWrite(kind: .today, text: String(repeating: "l", count: DailyPage.lineLimit))
        check(TeamMemory.noteLimit <= HeldMemoryList.previewLimit && DailyPage.lineLimit <= HeldMemoryList.previewLimit
              && HeldMemoryReview.compactIsComplete(note) && HeldMemoryReview.compactIsComplete(line) && !HeldMemoryList.label(note).hasSuffix("…"),
              "a held note or Today line is shown whole in its line, so its Save stays beside it")
        let body = String(repeating: "x", count: HeldMemoryList.previewLimit) + " END_OF_TEXT_7"
        let json = String(decoding: try! JSONSerialization.data(withJSONObject: ["section": "shared", "title": "Long", "body": body]), as: UTF8.self)
        let page = HeldMemoryWrite(kind: .page, text: body, target: "new page “Long” in Shared", proposal: json, agent: "codex")
        let future = HeldMemoryWrite(kind: .future, text: "changes “A” (details)", target: "Future", proposal: "{}", agent: "codex")
        check(!HeldMemoryReview.compactIsComplete(page) && !HeldMemoryReview.compactIsComplete(future) && HeldMemoryList.reviewTitle == "Review…",
              "page and Future changes always need their full review (offered as Review…)")
        let review = HeldMemoryReview.page(page, pages: [])
        check(review.destination == "New page Shared › “Long”" && review.sections.first?.entries.first?.text == body && review.problem == nil,
              "a page review carries the destination and the complete text, past the preview cutoff")
        check(HeldMemoryReview.future(future, project: nil).problem == "That held item can't be read.", "an unreadable Future proposal says so in its review")
        let renderer = ImageRenderer(content: HeldMemoryReviewPanel(review: review, saveTitle: "Save page", save: {}, discard: {}, close: {}).frame(width: 560))
        let size = renderer.nsImage?.size ?? .zero
        check(size.width >= 500 && size.height > 100, "the review panel renders (\(Int(size.width))×\(Int(size.height)) pt)")
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("MemoryForgetProvenance-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        AgentBriefing.folderOverride = root.appendingPathComponent("Synthetic About You"); AgentBriefing.usePreferencesBackstop = false; try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder) // already answered the Beta name notice
        var profile = UserProfile(); profile.preferredName = "Robin"
        try AgentBriefing.save(profile)
        units()
        reviewUnits()
        for sqlite in [false, true] {
            do { try await flow(root.appendingPathComponent(sqlite ? "sqlite" : "json"), sqlite: sqlite) }
            catch { check(false, "\(sqlite ? "SQLite" : "JSON") flow stopped: \(error.localizedDescription)") }
        }
        print("MemoryForgetProvenanceTests: \(checks) checks, \(failures) failures; synthetic data and fake transports only")
        if failures > 0 { exit(1) }
    }
}
