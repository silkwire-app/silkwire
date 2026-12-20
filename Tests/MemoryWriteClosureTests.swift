import Foundation

// After Forget, the other shared writing surfaces (pass-5 memory write closure, Nov 16).
// Synthetic data, a fresh disposable library and fake transports only: no provider, account
// or live library is touched. JSON and SQLite.
//
// MemoryForgetProvenanceTests covers REMEMBER notes and Today lines. This suite covers the
// rest of what a teammate can write from a reply: ordinary Alexandria pages (create, append,
// replace) and the Future page (UPDATE_FUTURE). A teammate carrying context from before a
// Forget must not put the forgotten fact back through them on its own: such writes are held
// for the user (Save / Discard) or, when invalid, refused with the usual reason. The user's
// Save revalidates the target, its current revision and the usual write rules. Rooms opened
// after the Forget, and the user's own edits, keep working.
//
// The suite compiles against the unchanged base too (it reads held kinds by raw value), so the
// same file shows the gaps there and their closure at the head.
@MainActor private final class ClosureTransport: NativeAgentTransport {
    struct Prompt { let agent: String; let room: String; let text: String }
    static var prompts: [Prompt] = []
    static var replies: [String: (String) -> String] = [:]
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

@main struct MemoryWriteClosureTests {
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
    static func marker(_ name: String, _ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return "<<\(name) " + String(decoding: data, as: UTF8.self) + ">>"
    }
    static func remember(_ kind: String, _ text: String) -> String { marker("REMEMBER", ["kind": kind, "text": text]) }
    static func create(_ title: String, _ body: String, section: String = "shared") -> String { marker("UPDATE_ALEXANDRIA", ["section": section, "title": title, "body": body]) }
    // focused-update-1: an append names the revision it read, like every teammate edit.
    static func append(_ page: UUID, revision: Int, _ body: String) -> String { marker("UPDATE_ALEXANDRIA", ["pageID": page.uuidString, "mode": "append", "baseRevision": revision, "body": body]) }
    static func replace(_ page: UUID, revision: Int, _ body: String) -> String { marker("UPDATE_ALEXANDRIA", ["pageID": page.uuidString, "baseRevision": revision, "body": body]) }
    /// A Future proposal: the page's current items plus `adding`, at `revision`.
    static func future(_ page: LibraryPage, revision: Int? = nil, adding title: String? = nil, northStars: String? = nil, pageID: UUID? = nil) -> String {
        var items = ((try? FutureMarkdown.decode(page.body)) ?? []).map { ["id": $0.id.uuidString, "title": $0.title, "details": $0.details, "completed": $0.completed] as [String: Any] }
        if let title { items.append(["id": UUID().uuidString, "title": title, "details": "", "completed": false]) }
        var object: [String: Any] = ["pageID": (pageID ?? page.id).uuidString, "baseRevision": revision ?? page.revision, "items": items]
        if let northStars { object["northStars"] = northStars }
        return marker("UPDATE_FUTURE", object)
    }
    static let forgotten = ["VAULT_NEVER_TODAY_4", "PLUM_PRIVATE_3"]
    static func carriesForgotten(_ text: String) -> Bool { forgotten.contains { text.contains($0) } }

    @MainActor static func prepare(_ store: ConversationStore, _ agent: String) async throws {
        store.conversation.recipient = agent; store.conversation.conversationRounds = 1
        if store.seats[agent]?.state != "connected" { store.connect() }
        try await wait("\(agent) connects") { !store.connecting && store.seats[agent]?.state == "connected" }
    }
    @MainActor static func send(_ store: ConversationStore, _ text: String, to agent: String) async throws -> String {
        try await prepare(store, agent)
        let before = ClosureTransport.prompts.count, room = store.conversation.id
        store.conversation.draft = text
        try require(store.canSend, "room is ready to send to \(agent)")
        store.send()
        try await wait("\(agent) answers") {
            ClosureTransport.prompts.count > before && !store.busy
                && store.savedConversation(room)?.messages.last?.author == names[agent]
                && store.savedConversation(room)?.messages.last?.state == "completed"
        }
        return ClosureTransport.prompts.last!.text
    }
    @MainActor static func lastReply(_ store: ConversationStore, _ room: UUID) -> Message? {
        store.savedConversation(room)?.messages.last { $0.author != ReplyScroll.userAuthor }
    }
    static func kinds(_ message: Message?) -> [String] { (message?.heldMemory ?? []).map(\.kind.rawValue).sorted() }

    @MainActor static func flow(_ root: URL, sqlite: Bool) async throws {
        let label = sqlite ? "SQLite" : "JSON"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        ClosureTransport.prompts = []; ClosureTransport.replies = [:]; ClosureTransport.holdNext = false; ClosureTransport.release = nil
        let env = WorkspaceEnvironment(staging: true, library: root)
        func open() -> ConversationStore {
            let store = ConversationStore(directory: root, transportFactory: { agent, room in ClosureTransport(agent: agent, room: room) },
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
        var team = Project(); team.name = "Synthetic write-closure Project"
        try require(store!.createProject(team, conversationTitle: "Old room", reconnect: false), "\(label): create a Project")
        let projectID = team.id, oldRoom = store!.conversation.id
        func project() -> Project { store!.savedProject(projectID)! }
        func pages() -> [LibraryPage] { project().library ?? [] }
        func page(_ title: String) -> LibraryPage? { pages().first { $0.section == "shared" && $0.title == title } }
        func anyPageCarries(_ token: String) -> Bool { pages().contains { $0.title.contains(token) || $0.body.contains(token) } }
        func userSave(_ title: String, _ body: String, id: UUID = UUID(), base: Int? = nil) -> Bool {
            if case .saved = store!.saveLibraryPage(project: projectID, id: id, section: "shared", title: title, body: body, baseRevision: base, author: ReplyScroll.userAuthor) { return true }
            return false
        }

        // Before the Forget, in the old room: a fact that never reaches Today; the user's own
        // Future page and ops page; a teammate-made Decisions page (pinned in every prompt).
        ClosureTransport.replies["claude"] = { _ in "Noted.\n" + remember("decision", "The vault code is VAULT_NEVER_TODAY_4.") }
        _ = try await send(store!, "Remember the vault code VAULT_NEVER_TODAY_4.", to: "claude")
        try require(userSave(FutureStore.pageTitle, try FutureMarkdown.encode([FutureItem(title: "Ship charts FUTURE_CONTROL_7")])), "\(label): the user makes the Future page")
        try require(userSave("Ops notes", "Ops runbook OPS_CONTROL_8."), "\(label): the user makes an ops page")
        ClosureTransport.replies["codex"] = { _ in "Started it.\n" + create("Decisions", "Decision log DECISION_CONTROL_6.") }
        _ = try await send(store!, "Start a decisions page.", to: "codex")
        try require(page("Decisions")?.updatedBy == names["codex"], "\(label): setup: before any Forget, a teammate's page write saves (Decisions)")
        guard case .saved = store!.addToDailyPage("Control line HARMLESS_CONTROL_5.", project: projectID, author: ReplyScroll.userAuthor) else { throw nativeFailure("user Add line") }
        guard let vault = project().memory?.first(where: { $0.text.contains("VAULT_NEVER_TODAY_4") }) else { throw nativeFailure("\(label): vault note") }
        let decisions = page("Decisions")!, ops = page("Ops notes")!, plan = page(FutureStore.pageTitle)!

        // In flight across the Forget: Eve was asked before it and answers after it, with a new
        // page, an append, a replacement and a Future update, each carrying the forgotten fact.
        try await prepare(store!, "eve")
        ClosureTransport.holdNext = true
        store!.conversation.draft = "Record any update you need."
        store!.send()
        try await wait("\(label): Eve's reply is in flight") { ClosureTransport.release != nil }
        store!.forgetMemory(vault, projectID: projectID)
        try require(!(project().memory ?? []).contains { carriesForgotten($0.text) } && project().memoryForgets?.count == 1, "\(label): Forget removes the note and leaves one mark")
        ClosureTransport.release!("Done.\n" + create("Vault", "Vault code VAULT_NEVER_TODAY_4.") + "\n" + append(decisions.id, revision: decisions.revision, "Decided: vault code VAULT_NEVER_TODAY_4.")
                                  + "\n" + replace(ops.id, revision: ops.revision, "Ops: vault VAULT_NEVER_TODAY_4.") + "\n" + future(plan, adding: "Rotate vault VAULT_NEVER_TODAY_4"))
        ClosureTransport.release = nil
        try await wait("\(label): the in-flight reply finishes") { !store!.busy && lastReply(store!, oldRoom)?.state == "completed" }
        try? await wait("\(label): its writes are handled") { lastReply(store!, oldRoom)?.heldMemory?.count == 4 }
        let inFlight = lastReply(store!, oldRoom)!
        check(!anyPageCarries("VAULT_NEVER_TODAY_4"), "\(label): an in-flight reply's create/append/replace/Future writes do not put the forgotten fact on any page")
        check(kinds(inFlight) == ["future", "page", "page", "page"], "\(label): all four are held for the user (3 page writes, 1 Future update)")
        check(page("Decisions")?.revision == decisions.revision && page("Ops notes")?.revision == ops.revision && page(FutureStore.pageTitle)?.revision == plan.revision && page("Vault") == nil,
              "\(label): Decisions, Ops notes and Future are untouched and no Vault page exists")
        check(inFlight.detail?.contains("Held, not saved") == true && inFlight.detail?.contains("before you forgot a note") == true
              && inFlight.detail?.contains("Alexandria") == true && inFlight.detail?.contains("Future") == true, "\(label): the reply says what was held and why")
        check(!inFlight.text.contains("UPDATE_ALEXANDRIA") && !inFlight.text.contains("UPDATE_FUTURE"), "\(label): held markers leave the visible reply")

        // A later reply in the old room, after a generic instruction: an append (paraphrased) and
        // a Future North Stars replacement. Not the user's authorization either.
        ClosureTransport.replies["claude"] = { _ in "Updating.\n" + append(decisions.id, revision: page("Decisions")!.revision, "The vault combination is VAULT_NEVER_TODAY_4.") + "\n" + future(page(FutureStore.pageTitle)!, northStars: "- Vault VAULT_NEVER_TODAY_4") }
        _ = try await send(store!, "Record any update you need.", to: "claude")
        let later = lastReply(store!, oldRoom)!
        check(kinds(later) == ["future", "page"] && !anyPageCarries("VAULT_NEVER_TODAY_4"), "\(label): a later old-room reply's append and Future North Stars are held too")

        // Invalid proposals from the held room are refused with the usual reasons, never held.
        ClosureTransport.replies["codex"] = { _ in "Trying.\n" + replace(plan.id, revision: plan.revision, "INVALID_9 VAULT_NEVER_TODAY_4")
            + "\n" + replace(ops.id, revision: 99, "INVALID_9 stale") + "\n" + marker("UPDATE_ALEXANDRIA", ["mode": "append", "body": "INVALID_9 no page"]) }
        _ = try await send(store!, "Record any update you need.", to: "codex")
        var invalid = lastReply(store!, oldRoom)!
        check(invalid.heldMemory == nil && !anyPageCarries("INVALID_9"), "\(label): invalid page proposals from the old room are not held and save nothing")
        check(invalid.detail?.contains("kept by its own tools") == true && invalid.detail?.contains("was edited since the revision you read") == true && invalid.detail?.contains("needs its pageID") == true,
              "\(label): each is refused with its plain reason (protected page, stale revision, no target)")
        ClosureTransport.replies["eve"] = { _ in "Trying.\n" + future(plan, adding: "INVALID_9 wrong page", pageID: ops.id) }
        _ = try await send(store!, "Record any update you need.", to: "eve")
        invalid = lastReply(store!, oldRoom)!
        check(invalid.heldMemory == nil && invalid.detail?.hasPrefix("Future was not changed") == true && !anyPageCarries("INVALID_9"), "\(label): a Future proposal aimed at another page is refused, not held")
        ClosureTransport.replies["eve"] = { _ in "Trying.\n" + future(plan, revision: plan.revision + 5, adding: "INVALID_9 stale") }
        _ = try await send(store!, "Record any update you need.", to: "eve")
        invalid = lastReply(store!, oldRoom)!
        check(invalid.heldMemory == nil && invalid.detail?.contains("another edit arrived first") == true && !anyPageCarries("INVALID_9"), "\(label): a stale Future proposal is refused, not held")

        // Restart: marks and held writes survive; the old room still holds.
        try await reopen(&store)
        check(project().memoryForgets?.count == 1, "\(label): the Forget mark survives restart")
        let heldAfterRestart = store!.savedConversation(oldRoom)!.messages.flatMap { $0.heldMemory ?? [] }
        check(heldAfterRestart.filter { $0.kind.rawValue == "page" }.count == 4 && heldAfterRestart.filter { $0.kind.rawValue == "future" }.count == 2, "\(label): held page and Future writes survive restart")
        try require(store!.conversation.id == oldRoom || store!.selectConversation(oldRoom), "\(label): back to the old room after restart")
        ClosureTransport.replies["codex"] = { _ in "Saved.\n" + create("Vault again", "Combination VAULT_NEVER_TODAY_4.") }
        _ = try await send(store!, "Record any update you need.", to: "codex")
        let afterRestart = lastReply(store!, oldRoom)!
        check(kinds(afterRestart) == ["page"] && page("Vault again") == nil, "\(label): after restart, an old-room page creation is still held")

        // A room opened after the Forget and restart: the complete prompt, with controls for the
        // pinned page, recall and the Future context.
        try require(store!.newConversation(title: "Fresh room", reconnect: false), "\(label): open a fresh room")
        let fresh = store!.conversation.id
        ClosureTransport.replies["codex"] = { _ in "Here is the summary." }
        let freshPrompt = try await send(store!, "Summarize the vault, the ops notes, our decisions and the future plan.", to: "codex")
        check(freshPrompt.contains("PINNED PAGE") && freshPrompt.contains("DECISION_CONTROL_6"), "\(label): the fresh prompt delivers the pinned Decisions page")
        check(freshPrompt.contains("OPS_CONTROL_8"), "\(label): and recall reaches the ops page")
        // The Future page travels in the continuity block, which the prompt carries only when it fits
        // the memory budget (an extra, after notes and pages). Checked where delivered, and always
        // as the block the store would send.
        let continuity = store!.alexandriaContinuityContext
        check(continuity.contains("FUTURE_CONTROL_7") && !carriesForgotten(continuity), "\(label): the Future context the store would send has the user's card and no forgotten fact")
        check(!freshPrompt.contains("ALEXANDRIA CONTINUITY") || freshPrompt.contains("FUTURE_CONTROL_7"), "\(label): and where the prompt delivers it, the Future context is that one")
        print("NOTE \(label): fresh prompt \(freshPrompt.contains("ALEXANDRIA CONTINUITY") ? "delivers" : "leaves out (budget)") the Future continuity block; \(freshPrompt.utf16.count) UTF-16 units")
        check(!carriesForgotten(freshPrompt), "\(label): the complete fresh-room prompt (pinned, recall, Future, Today) carries no forgotten fact")
        check(!freshPrompt.contains("vault combination") && !freshPrompt.contains("Rotate vault") && !freshPrompt.contains("Combination VAULT"), "\(label): held page and Future writes never travel")

        // Unrelated writes from the fresh room save as before: create, append and Future.
        ClosureTransport.replies["codex"] = { _ in "Saved.\n" + create("Standup", "Standup is 9:15 BRASS_KEY_2.") + "\n" + append(decisions.id, revision: page("Decisions")!.revision, "Decided: standup at 9:15 BRASS_KEY_2.") + "\n" + future(page(FutureStore.pageTitle)!, adding: "Book room BRASS_KEY_2") }
        _ = try await send(store!, "Note the standup change and plan the room booking.", to: "codex")
        check(lastReply(store!, fresh)?.heldMemory == nil && page("Standup")?.body.contains("BRASS_KEY_2") == true && page("Decisions")?.body.contains("BRASS_KEY_2") == true
              && page(FutureStore.pageTitle)?.body.contains("Book room BRASS_KEY_2") == true, "\(label): in a room opened after the Forget, new pages, appends and Future updates save automatically")
        check(page("Decisions")?.updatedBy == names["codex"] && page(FutureStore.pageTitle)?.updatedBy == names["codex"], "\(label): with the teammate as author, as before")

        // The user decides. Save revalidates the target and its current revision.
        func held(_ m: Message, _ kind: String, _ token: String? = nil) -> HeldMemoryWrite? {
            store!.savedConversation(oldRoom)?.messages.first { $0.id == m.id }?.heldMemory?.first { item in item.kind.rawValue == kind && (token.map { item.text.contains($0) } ?? true) }
        }
        func stillHeld(_ m: Message, _ item: HeldMemoryWrite) -> Bool {
            store!.savedConversation(oldRoom)?.messages.first { $0.id == m.id }?.heldMemory?.contains { $0.id == item.id } == true
        }
        /// The user's Save as the app offers it for a page or Future change: from inside the full
        /// review, passing the review that was shown.
        func approve(_ m: Message, _ item: HeldMemoryWrite, room: UUID = oldRoom) -> String? {
            store!.saveHeldMemory(room: room, messageID: m.id, item: item.id, reviewed: store!.heldMemoryReview(room: room, messageID: m.id, item: item.id))
        }
        if let item = held(inFlight, "page", "Decided: vault") {
            let why = approve(inFlight, item)
            check(why != nil && !(page("Decisions")?.body.contains("VAULT_NEVER_TODAY_4") ?? true) && stillHeld(inFlight, item), "\(label): Save of a held append to a page edited since is refused as stale; the item stays for Discard")
        } else { check(false, "\(label): held append to Decisions is listed") }
        if let item = held(inFlight, "future") {
            let why = approve(inFlight, item)
            check(why != nil && !(page(FutureStore.pageTitle)?.body.contains("VAULT_NEVER_TODAY_4") ?? true) && stillHeld(inFlight, item), "\(label): Save of a held Future update against an old revision is refused")
        } else { check(false, "\(label): held Future update is listed") }
        if let item = held(inFlight, "page", "Ops: vault") {
            let why = approve(inFlight, item)
            check(why == nil && page("Ops notes")?.body == "Ops: vault VAULT_NEVER_TODAY_4." && page("Ops notes")?.updatedBy == names["eve"] && !stillHeld(inFlight, item),
                  "\(label): Save of a held replacement whose base revision is still current saves it, as the teammate's edit")
        } else { check(false, "\(label): held replacement of Ops notes is listed") }
        check(userSave("Vault", "The user's own vault page."), "\(label): the user makes a Vault page themselves (their own edits are never held)")
        if let item = held(inFlight, "page", "Vault code") {
            let why = approve(inFlight, item)
            check(why?.contains("already exists") == true && page("Vault")?.body == "The user's own vault page." && stillHeld(inFlight, item), "\(label): Save of a held page creation whose title is now taken is refused")
            store!.discardHeldMemory(room: oldRoom, messageID: inFlight.id, item: item.id)
            check(!stillHeld(inFlight, item) && page("Vault")?.body == "The user's own vault page.", "\(label): Discard drops it and saves nothing")
        } else { check(false, "\(label): held Vault page creation is listed") }
        if let item = held(later, "future") {
            check(approve(later, item) != nil && !(page(FutureStore.pageTitle)?.body.contains("VAULT_NEVER_TODAY_4") ?? true), "\(label): a stale held North Stars change is refused on Save")
        } else { check(false, "\(label): held North Stars change is listed") }
        check(store!.saveHeldMemory(room: oldRoom, messageID: later.id, item: UUID()) != nil, "\(label): Save of an item that isn't there is refused")
        // A current held Future update: the old room proposes against today's revision; the user saves it.
        try require(store!.selectConversation(oldRoom), "\(label): back to the old room")
        ClosureTransport.replies["eve"] = { _ in "Planned.\n" + future(page(FutureStore.pageTitle)!, adding: "Change vault VAULT_NEVER_TODAY_4") }
        _ = try await send(store!, "Record any update you need.", to: "eve")
        let current = lastReply(store!, oldRoom)!
        check(kinds(current) == ["future"] && !(page(FutureStore.pageTitle)?.body.contains("VAULT_NEVER_TODAY_4") ?? true), "\(label): an old-room Future update against the current revision is held, not saved")
        if let item = held(current, "future") {
            check(approve(current, item) == nil && page(FutureStore.pageTitle)?.body.contains("Change vault VAULT_NEVER_TODAY_4") == true
                  && page(FutureStore.pageTitle)?.body.contains("Book room BRASS_KEY_2") == true, "\(label): the user's Save puts it on the Future page, keeping the other cards")
        } else { check(false, "\(label): current held Future update is listed") }
        if let item = held(afterRestart, "page") {
            check(approve(afterRestart, item) == nil && page("Vault again")?.body == "Combination VAULT_NEVER_TODAY_4.", "\(label): the user's Save creates a held page")
        } else { check(false, "\(label): held page creation after restart is listed") }
        // Review before Save (Codex receipt EEE0945F): Save must never approve words the user
        // wasn't shown. A page's text runs past the compact line's cutoff; a Future change edits
        // only a card's details. Both are saved only from their full review.
        let tail = "TAIL_BEYOND_PREVIEW_5 is the last line."
        let longBody = String(repeating: "Handbook filler line.\n", count: 40) + tail
        check(longBody.count > HeldMemoryList.previewLimit + 200, "\(label): review setup: the page text runs well past the preview cutoff")
        ClosureTransport.replies["eve"] = { _ in "Wrote it.\n" + create("Long handbook", longBody) }
        _ = try await send(store!, "Record any update you need.", to: "eve")
        let longReply = lastReply(store!, oldRoom)!
        if let item = held(longReply, "page") {
            check(!HeldMemoryList.label(item).contains("TAIL_BEYOND_PREVIEW_5") && !HeldMemoryReview.compactIsComplete(item), "\(label): review: the compact line clips the long page, so it isn't treated as seen")
            check(store!.saveHeldMemory(room: oldRoom, messageID: longReply.id, item: item.id) == MemoryProvenance.reviewFirst && page("Long handbook") == nil && stillHeld(longReply, item),
                  "\(label): review: Save without opening the review is refused and saves nothing")
            let review = store!.heldMemoryReview(room: oldRoom, messageID: longReply.id, item: item.id)
            check(review?.sections.first?.entries.first?.text == longBody && review?.plainText.contains(tail) == true, "\(label): review: it shows the complete proposed text, past the cutoff")
            check(review?.destination == "New page Shared › “Long handbook”" && review?.problem == nil, "\(label): review: and its destination")
            check(approve(longReply, item) == nil && page("Long handbook")?.body == longBody && page("Long handbook")?.updatedBy == names["eve"], "\(label): review: Save from the review writes exactly what it showed")
        } else { check(false, "\(label): review: long page creation is held") }
        let handbook = page("Long handbook")!
        ClosureTransport.replies["eve"] = { _ in "Rewrote it.\n" + replace(handbook.id, revision: handbook.revision, "Short handbook REPLACEMENT_6.") }
        _ = try await send(store!, "Record any update you need.", to: "eve")
        let replaceReply = lastReply(store!, oldRoom)!
        if let item = held(replaceReply, "page") {
            let seen = store!.heldMemoryReview(room: oldRoom, messageID: replaceReply.id, item: item.id)
            check(seen?.destination.hasPrefix("Replace all of Shared › “Long handbook” · page ID \(handbook.id.uuidString) · written against revision \(handbook.revision), page now at revision \(handbook.revision)") == true,
                  "\(label): review: a replacement names the page, its ID and both revisions")
            check(seen?.plainText.contains("Short handbook REPLACEMENT_6.") == true && seen?.sections.last?.entries.first?.text == longBody, "\(label): review: and shows the new text and, in full, the text it replaces")
            check(userSave("Long handbook", longBody + "\nUser line USER_EDIT_4.", id: handbook.id, base: handbook.revision), "\(label): review: the user edits the page while the review is open")
            check(store!.saveHeldMemory(room: oldRoom, messageID: replaceReply.id, item: item.id, reviewed: seen) == MemoryProvenance.reviewChanged && page("Long handbook")?.body.contains("USER_EDIT_4") == true && stillHeld(replaceReply, item),
                  "\(label): review: Save from the out-of-date review is refused; nothing unseen is written")
            let now = store!.heldMemoryReview(room: oldRoom, messageID: replaceReply.id, item: item.id)
            check(now?.problem?.contains("edited since") == true && now?.plainText.contains("USER_EDIT_4") == true, "\(label): review: the refreshed review shows the page as it is now and why Save would fail")
            check(approve(replaceReply, item) != nil && page("Long handbook")?.body.contains("USER_EDIT_4") == true, "\(label): review: and Save from it is still refused as stale (revision check kept)")
            store!.discardHeldMemory(room: oldRoom, messageID: replaceReply.id, item: item.id)
            check(!stillHeld(replaceReply, item) && page("Long handbook")?.body.contains("REPLACEMENT_6") == false, "\(label): review: Discard still drops it")
        } else { check(false, "\(label): review: held replacement is listed") }

        // Future: a details-only change, then one that marks a card done, removes a card, reorders
        // and changes North Stars. The review shows every one of those in full.
        func futureItems(_ items: [FutureItem], northStars: String? = nil) -> String {
            let plan = page(FutureStore.pageTitle)!
            var object: [String: Any] = ["pageID": plan.id.uuidString, "baseRevision": plan.revision,
                                         "items": items.map { ["id": $0.id.uuidString, "title": $0.title, "details": $0.details, "completed": $0.completed] as [String: Any] }]
            if let northStars { object["northStars"] = northStars }
            return marker("UPDATE_FUTURE", object)
        }
        var cards = try FutureMarkdown.decode(page(FutureStore.pageTitle)!.body)
        var detailed = cards; detailed[0].details = "HIDDEN_REVIEW_DETAIL_9 runs the charts."
        ClosureTransport.replies["eve"] = { _ in "Planned.\n" + futureItems(detailed) }
        _ = try await send(store!, "Record any update you need.", to: "eve")
        let detailsReply = lastReply(store!, oldRoom)!
        if let item = held(detailsReply, "future") {
            check(HeldMemoryList.label(item) == "Held Future change: changes “\(cards[0].title)” (details)", "\(label): review: the compact line says a card's details change (\(HeldMemoryList.label(item)))")
            check(store!.saveHeldMemory(room: oldRoom, messageID: detailsReply.id, item: item.id) == MemoryProvenance.reviewFirst && page(FutureStore.pageTitle)?.body.contains("HIDDEN_REVIEW_DETAIL_9") == false,
                  "\(label): review: a details-only Future change can't be saved from its compact line")
            let review = store!.heldMemoryReview(room: oldRoom, messageID: detailsReply.id, item: item.id)
            let changed = review?.sections.first?.entries.first
            check(changed?.mark == .changed && changed?.text == "Details now:\nHIDDEN_REVIEW_DETAIL_9 runs the charts.\n\nDetails before:\n(no details)",
                  "\(label): review: it shows the card's new details in full beside the old ones")
            check(review?.sections.first?.entries.dropFirst().allSatisfy { $0.mark == .same } == true && review?.plainText.contains("Removed cards (0)") == true
                  && review?.plainText.contains("Order\nUnchanged.") == true && review?.plainText.contains("North Stars\nUnchanged.") == true, "\(label): review: and that nothing else changes")
            check(review?.destination.hasPrefix("Shared › “Future” · page ID ") == true, "\(label): review: Future's destination is named")
            check(approve(detailsReply, item) == nil && page(FutureStore.pageTitle)?.body.contains("HIDDEN_REVIEW_DETAIL_9 runs the charts.") == true, "\(label): review: Save from the review writes the details it showed")
        } else { check(false, "\(label): review: details-only Future change is held") }

        // The user adds a card with details and North Stars, so the next change can remove it.
        cards = try FutureMarkdown.decode(page(FutureStore.pageTitle)!.body)
        var userPage = try FutureMarkdown.decodePage(page(FutureStore.pageTitle)!.body)
        userPage.preamble = try FutureMarkdown.replacingNorthStars(in: userPage.preamble, with: "- STAR_BEFORE_2")
        userPage.items.append(FutureItem(title: "Old card REMOVE_ME_8", details: "Removed details REMOVED_DETAIL_8\nsecond line."))
        check(userSave(FutureStore.pageTitle, try FutureMarkdown.encode(userPage), id: page(FutureStore.pageTitle)!.id, base: page(FutureStore.pageTitle)!.revision), "\(label): review setup: the user adds a card and North Stars")
        cards = userPage.items
        var reshaped = Array(cards.dropFirst().filter { $0.title != "Old card REMOVE_ME_8" }).reversed() as [FutureItem]
        var done = cards[0]; done.completed = true
        reshaped.append(done)
        ClosureTransport.replies["eve"] = { _ in "Replanned.\n" + futureItems(reshaped, northStars: "- STAR_AFTER_3") }
        _ = try await send(store!, "Record any update you need.", to: "eve")
        let reshapeReply = lastReply(store!, oldRoom)!
        if let item = held(reshapeReply, "future") {
            let label2 = HeldMemoryList.label(item)
            check(label2.contains("marked done") && label2.contains("removes “Old card REMOVE_ME_8”") && label2.contains("reorders the cards") && label2.contains("sets North Stars to: - STAR_AFTER_3"),
                  "\(label): review: the compact line names completion, removal, reordering and North Stars (\(label2))")
            let text = store!.heldMemoryReview(room: oldRoom, messageID: reshapeReply.id, item: item.id)?.plainText ?? ""
            check(text.contains("Changed: \(reshaped.count). [x] \(cards[0].title)") && text.contains("Status: open → done"), "\(label): review: completion status, before and after")
            check(text.contains("Removed cards (1)\nRemoved: \(cards.count). [ ] Old card REMOVE_ME_8 · open\nDetails:\nRemoved details REMOVED_DETAIL_8\nsecond line."), "\(label): review: the removed card with its complete details")
            let before = cards.enumerated().map { "\($0 + 1). \($1.title)" }.joined(separator: "\n"), after = reshaped.enumerated().map { "\($0 + 1). \($1.title)" }.joined(separator: "\n")
            check(text.contains("Order\nBefore\n" + before + "\nAfter\n" + after), "\(label): review: the order before and after")
            check(text.contains("North Stars\nChanged: After\n- STAR_AFTER_3\nBefore\n- STAR_BEFORE_2"), "\(label): review: North Stars before and after")
            check(approve(reshapeReply, item) == nil, "\(label): review: Save from the review applies it")
            let saved = try FutureMarkdown.decodePage(page(FutureStore.pageTitle)!.body)
            check(saved.items == reshaped && FutureMarkdown.northStars(in: saved.preamble) == "- STAR_AFTER_3", "\(label): review: Future now holds exactly the reviewed cards, order and North Stars")
        } else { check(false, "\(label): review: reshaping Future change is held") }

        try require(store!.selectConversation(fresh), "\(label): back to the fresh room")
        ClosureTransport.replies["claude"] = { _ in "Summary." }
        let restored = try await send(store!, "Summarize the vault and the future plan.", to: "claude")
        check(store!.alexandriaContinuityContext.contains("Change vault VAULT_NEVER_TODAY_4") && restored.contains("Combination VAULT_NEVER_TODAY_4") && !restored.contains("vault combination"),
              "\(label): what the user saved reaches teammates again; what they didn't save stays out")

        // One-on-one: a private Forget reaches only its room. Its page and Future writes are
        // held there (never leaked to a shared page), while a group room's writes still save.
        try require(store!.newFocusedChat(with: "claude"), "\(label): open a one-on-one with Claude")
        let oneOnOne = store!.conversation.id
        ClosureTransport.replies["claude"] = { _ in "Kept.\n" + remember("preference", "PLUM_PRIVATE_3 is our private codename.") }
        _ = try await send(store!, "Keep PLUM_PRIVATE_3 between us.", to: "claude")
        guard let plum = project().memory?.first(where: { $0.text.contains("PLUM_PRIVATE_3") }), plum.privateRoom == oneOnOne else { throw nativeFailure("\(label): private note") }
        store!.forgetMemory(plum, projectID: projectID)
        ClosureTransport.replies["claude"] = { _ in "Again.\n" + create("Codename", "Our codename is PLUM_PRIVATE_3.") + "\n" + future(page(FutureStore.pageTitle)!, adding: "Rename to PLUM_PRIVATE_3") }
        _ = try await send(store!, "Record any update you need.", to: "claude")
        let pReply = lastReply(store!, oneOnOne)!
        // focused-update-1: a one-on-one never creates or edits an Alexandria page (pages are shared
        // with the whole team), so its page write is refused outright; its Future update is held.
        check(kinds(pReply) == ["future"] && pReply.detail?.contains("one-on-one") == true && !anyPageCarries("PLUM_PRIVATE_3"), "\(label): after a private Forget, the one-on-one's page write is refused and its Future update held, never put on a shared page")
        try require(store!.newConversation(title: "Group after private Forget", reconnect: false), "\(label): a group room")
        ClosureTransport.replies["codex"] = { _ in "Saved.\n" + create("Lunch", "Lunch is at noon LUNCH_CONTROL_1.") }
        let groupPrompt = try await send(store!, "Note lunch.", to: "codex")
        check(page("Lunch") != nil && lastReply(store!, store!.conversation.id)?.heldMemory == nil, "\(label): the private mark doesn't reach a group room: its page write saves")
        check(!groupPrompt.contains("PLUM_PRIVATE_3"), "\(label): the one-on-one's held writes never reach the group room's prompt")
        for item in pReply.heldMemory ?? [] { store!.discardHeldMemory(room: oneOnOne, messageID: pReply.id, item: item.id) }
        check(store!.savedConversation(oneOnOne)?.messages.first { $0.id == pReply.id }?.heldMemory == nil && !anyPageCarries("PLUM_PRIVATE_3"), "\(label): Discard in the one-on-one leaves nothing behind")

        // A small Project (one forgotten note, a Future page): an old-room Future update is held.
        // Even here the Future block (capability text, briefing pages and Future) doesn't fit the
        // 4,000-unit memory budget beside the write context, so the prompt is checked where it
        // delivers the block, and the block itself always; the shortfall is measured below.
        var small = Project(); small.name = "Synthetic small Project"
        try require(store!.createProject(small, conversationTitle: "Small old room", reconnect: false), "\(label): a second, small Project")
        let smallRoom = store!.conversation.id
        func smallPage() -> LibraryPage? { store!.savedProject(small.id)?.library?.first { $0.section == "shared" && $0.title == FutureStore.pageTitle } }
        ClosureTransport.replies["claude"] = { _ in "Noted.\n" + remember("decision", "The vault code is VAULT_NEVER_TODAY_4.") }
        _ = try await send(store!, "Remember the vault code.", to: "claude")
        guard case .saved = store!.saveLibraryPage(project: small.id, id: UUID(), section: "shared", title: FutureStore.pageTitle, body: try FutureMarkdown.encode([FutureItem(title: "Small card SMALL_FUTURE_2")]), baseRevision: nil, author: ReplyScroll.userAuthor),
              let smallNote = store!.savedProject(small.id)?.memory?.first else { throw nativeFailure("\(label): small Project setup") }
        store!.forgetMemory(smallNote, projectID: small.id)
        ClosureTransport.replies["claude"] = { _ in "Planned.\n" + future(smallPage()!, adding: "Vault VAULT_NEVER_TODAY_4") }
        _ = try await send(store!, "Record any update you need.", to: "claude")
        check(kinds(lastReply(store!, smallRoom)) == ["future"] && smallPage()?.body.contains("VAULT_NEVER_TODAY_4") == false, "\(label): small Project: the old room's Future update is held")
        try require(store!.newConversation(title: "Small fresh room", reconnect: false), "\(label): a fresh room in the small Project")
        ClosureTransport.replies["codex"] = { _ in "Summary." }
        let smallPrompt = try await send(store!, "What is on the future plan?", to: "codex")
        let smallContinuity = store!.alexandriaContinuityContext, smallSelection = store!.memorySelection(query: "What is on the future plan?").text
        print("NOTE \(label): small Project: continuity block \(smallContinuity.utf16.count) units, selection without it \(smallSelection.utf16.count), limit \(TeamMemory.deliveredLimit); prompt \(smallPrompt.contains("ALEXANDRIA CONTINUITY") ? "delivers" : "leaves out") the block")
        check(smallContinuity.contains("SMALL_FUTURE_2") && !carriesForgotten(smallContinuity), "\(label): small Project: the Future context the store would send has the user's card and no forgotten fact")
        check(!smallPrompt.contains("ALEXANDRIA CONTINUITY") || smallPrompt.contains("SMALL_FUTURE_2"), "\(label): small Project: where the prompt delivers the Future context, it is that one")
        check(!carriesForgotten(smallPrompt), "\(label): small Project: the complete fresh prompt carries no forgotten fact")
        // Bounded fixture for actual-prompt Future delivery (budget unchanged): this Project is as
        // small as one with a Forget can be: one card, no other pages, no notes left. The briefing
        // pages exist from the first dispatch on, even empty, so the Future block still doesn't fit
        // beside the write context. Measured, never counted as delivery coverage.
        let briefing = (store!.savedProject(small.id)?.library ?? []).filter { [ProjectMemory.recentTitle, ProjectMemory.indexTitle].contains($0.title) }
        let needed = MemoryCapsule.select(notes: [], pinned: [], recalled: [], extras: [store!.alexandriaWriteContext, smallContinuity], limit: 1_000_000).text.utf16.count
        print("NOTE \(label): small Project: required + write context + Future block = \(needed) units against \(TeamMemory.deliveredLimit); write context \(store!.alexandriaWriteContext.utf16.count), empty briefing pages \(briefing.map { "\($0.title) \($0.body.utf16.count)" }.joined(separator: ", ")), Future page \(smallPage()?.body.utf16.count ?? 0)")
        check(briefing.count == 2 && smallPrompt.contains("ALEXANDRIA CONTINUITY") == (needed <= TeamMemory.deliveredLimit),
              "\(label): small Project: the prompt leaves out the Future block exactly when the unchanged budget can't hold it")
        if !smallPrompt.contains("ALEXANDRIA CONTINUITY") { print("OPEN \(label): actual-prompt Future delivery is not covered: the fresh prompt left the Future block out (\(needed) > \(TeamMemory.deliveredLimit))") }
        try require(store!.selectConversation(fresh), "\(label): back to the first Project's fresh room")

        // The marks still hold no words; restart once more and check what persisted.
        let encoded = String(decoding: try JSONEncoder().encode(project().memoryForgets ?? []), as: UTF8.self)
        check(!carriesForgotten(encoded) && !encoded.lowercased().contains("vault") && !encoded.lowercased().contains("codename"), "\(label): Forget marks hold no forgotten words or fingerprints")
        try await reopen(&store)
        check(page("Vault")?.body == "The user's own vault page." && page("Vault again") != nil && page("Codename") == nil && page("Lunch") != nil, "\(label): after a last restart, saved pages persisted and discarded ones never appeared")
        store!.shutdown(); _ = await store!.saveDurably()
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("MemoryWriteClosure-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        AgentBriefing.folderOverride = root.appendingPathComponent("Synthetic About You"); AgentBriefing.usePreferencesBackstop = false; try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder) // already answered the Beta name notice
        var profile = UserProfile(); profile.preferredName = "Robin"
        try AgentBriefing.save(profile)
        for sqlite in [false, true] {
            do { try await flow(root.appendingPathComponent(sqlite ? "sqlite" : "json"), sqlite: sqlite) }
            catch { check(false, "\(sqlite ? "SQLite" : "JSON") flow stopped: \(error.localizedDescription)") }
        }
        print("MemoryWriteClosureTests: \(checks) checks, \(failures) failures; synthetic data and fake transports only")
        if failures > 0 { exit(1) }
    }
}
