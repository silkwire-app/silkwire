import Foundation
import AppKit

// Combined Stage 3 (Stage 3b fixes d820cbe + outside Codex's asker-only answers 175d901),
// tests 4b, 4c, 4d1 and 4d2. Tests only: a failure here is reported, not fixed.
//
//  4b. One Stop that ends two turns: the answer's delivery notice is still shown afterwards
//      and is not replaced by "Turn ended".
//  4c. The connection closes while an answer is being sent (Claude Code 1's setup: the send
//      is in flight for 400 ms): "Delivery to Claude unconfirmed", the question stays open,
//      the draft is NOT restored, nothing is resent.
//  4d1. Five rooms replying; a question answered inside one of them with the asker's chip
//      un-selected: only the asker receives it, chips unchanged. Open room and a column.
//  4d2. Five rooms replying; a question answered in a SIXTH room: blocked by the room limit,
//      no sixth reply starts, question open, draft kept, plain notice. A freed room enables
//      a retry but sends nothing by itself; Jason's next explicit answer or Send delivers it
//      exactly once.
//
// Synthetic transports and temporary JSON/SQLite libraries only. Nothing is sent.

@MainActor private final class CSTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String, roomID: String
    /// Times send was entered (the provider boundary) and the request IDs that got through.
    var entered = 0
    var requests: [String] = []
    var texts: [String] = []
    var delay = 0
    var closed = false
    init(agent: String, roomID: String) { self.agent = agent; self.roomID = roomID }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = saved ?? ProviderIdentity(id: "synthetic-combined-" + UUID().uuidString.prefix(8), started: false); return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        entered += 1
        if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
        requests.append(requestID); texts.append(text)
        // Replies stay open until the test finishes or stops them.
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Stopped by Jason")) }
    func stopPrevious() async throws {}
    func close() { closed = true }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic only") }
}

@MainActor private final class CSFixture {
    let root: URL
    var store: ConversationStore!
    let team: UUID, eve: UUID, claude: UUID, codex: UUID, claude2: UUID, spare: UUID
    var five: [UUID] { [team, eve, claude, codex, claude2] }
    final class Box { var made: [CSTransport] = [] }
    let box = Box()

    init(sql: Bool) throws {
        root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("CombinedStage3-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var project = Project(); project.name = "Synthetic Project"; project.participants = ["eve", "claude", "codex"]
        func room(_ title: String, recipient: String, focused: String? = nil) -> Conversation {
            var value = Conversation(); value.title = title; value.projectID = project.id; value.recipient = recipient; value.focusedAgent = focused
            value.conversationRounds = 1
            value.messages = [Message(author: "Jason", text: title + " earlier line.", state: "sent")]
            return value
        }
        let rooms = [room("Team", recipient: "eve,claude,codex"), room("Eve · one on one", recipient: "eve", focused: "eve"),
                     room("Claude · one on one", recipient: "claude", focused: "claude"), room("Codex · one on one", recipient: "codex", focused: "codex"),
                     room("Claude · second room", recipient: "claude", focused: "claude"), room("Spare", recipient: "eve", focused: "eve")]
        team = rooms[0].id; eve = rooms[1].id; claude = rooms[2].id; codex = rooms[3].id; claude2 = rooms[4].id; spare = rooms[5].id
        var workspace = ConversationWorkspace(activeID: team, conversations: rooms, projects: [project]); workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: root), box = self.box
        store = ConversationStore(directory: root, transportFactory: { agent, roomID in
            let fake = CSTransport(agent: agent, roomID: roomID); box.made.append(fake); return fake
        }, environment: environment, workspaceSandbox: environment, sqlite: sql)
        store.completionHandler = { _ in }; store.builderCompletionHandler = {}
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
        store.setBackgroundRoom(true)
    }
    func wait(_ label: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<800 { if predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw nativeFailure("Fixture timeout: " + label)
    }
    func settle(_ ms: Int = 300) async { try? await Task.sleep(for: .milliseconds(ms)) }
    func room(_ id: UUID) -> Conversation { id == store.conversation.id ? store.conversation : store.savedConversation(id)! }
    func state(_ id: UUID) -> ConversationStore.RoomPaneState? { store.columnState(id) }
    func key(_ id: UUID) -> String { id.uuidString.lowercased() }
    func transport(_ agent: String, in id: UUID) -> CSTransport? { box.made.last { $0.agent == agent && $0.roomID == key(id) && !$0.closed } }
    /// Every request that crossed the provider boundary, by room and teammate.
    func sent() -> [String: Int] { box.made.reduce(into: [:]) { $0[$1.roomID + "/" + $1.agent, default: 0] += $1.entered } }
    func newSends(since before: [String: Int]) -> [String: Int] {
        var out: [String: Int] = [:]
        for (key, count) in sent() where count != (before[key] ?? 0) { out[key] = count - (before[key] ?? 0) }
        return out
    }
    func open(_ id: UUID) async throws {
        if store.conversation.id != id { guard store.selectConversation(id) else { throw nativeFailure("could not open " + room(id).title + ": " + store.status) } }
        if store.openRoomState.needsConnection { store.connect() }
        try await wait("ready in " + room(id).title) { !self.store.connecting && !self.store.openRoomState.needsConnection }
        await settle(100)
    }
    func setDraft(_ text: String, in id: UUID) { if id == store.conversation.id { store.conversation.draft = text } else { store.setDraft(text, for: id) } }
    func lastRequest(_ id: UUID) -> String? { room(id).messages.last { $0.author == "Jason" }?.requestId }
    func streaming(_ id: UUID, _ request: String) -> Bool { room(id).messages.contains { $0.requestId == request && $0.author != "Jason" && $0.state == "streaming" } }
    func send(_ text: String, in id: UUID) async throws -> String {
        setDraft(text, in: id)
        try await wait("can send in " + room(id).title) { self.state(id)?.canSend == true }
        store.send(in: id)
        guard let request = lastRequest(id) else { throw nativeFailure("Send reserved nothing in " + room(id).title) }
        try await wait("dispatched in " + room(id).title) { self.box.made.contains { $0.requests.contains(request) } && self.streaming(id, request) }
        return request
    }
    /// A completed question from `author` in room `id`, open or not.
    func question(_ author: String, in id: UUID, _ text: String = "Which one?") -> UUID {
        var message = Message(author: author, text: "A question for Jason.", state: "completed")
        message.ask = JasonAsk(question: text, choices: ["Yes", "No"])
        if id == store.conversation.id { store.conversation.messages.append(message) }
        else { _ = store.updateConversation(id) { $0.messages.append(message) } }
        return message.id
    }
    func ask(_ q: UUID, in id: UUID) -> JasonAsk? { room(id).messages.first { $0.id == q }?.ask }
    func finishAll(_ id: UUID) {
        for t in box.made where t.roomID == key(id) && !t.closed {
            for _ in t.requests { t.eventHandler?(.delta("Synthetic reply. ")); t.eventHandler?(.finished(status: "completed", message: nil)) }
        }
    }
    func close() async {
        if let store { store.completionHandler = nil; store.shutdown(); _ = await store.saveDurably() }
        store = nil
        try? FileManager.default.removeItem(at: root)
    }
}

@main struct CombinedStage3AnswerTests {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        for sql in [false, true] {
            let kind = sql ? "SQLite" : "JSON"

            // 4b. One Stop ends two turns: an ordinary reply in flight, the answer waiting behind it.
            var fb: CSFixture?
            do {
                let f = try CSFixture(sql: sql); fb = f
                try await f.open(f.claude)
                let first = try await f.send("An ordinary message first", in: f.claude)
                let claude = f.transport("claude", in: f.claude)!
                let q = f.question("Claude", in: f.claude)
                f.store.answerAskInOwnWords(q); f.store.conversation.draft += "My answer, waiting behind the reply"
                let words = f.store.conversation.draft
                f.store.send()
                let answerRequest = f.lastRequest(f.claude) ?? ""
                await f.settle(200)
                check(answerRequest != first && claude.entered == 1, kind + " 4b: the answer waits behind Claude's reply (not yet sent)")
                f.store.stop() // one Stop, two turns
                try await f.wait("both turns ended") { !f.store.busy && !f.store.stopping }
                await f.settle(400)
                let input = f.room(f.claude).messages.first { $0.author == "Jason" && $0.requestId == answerRequest }
                print("OBSERVED \(kind) 4b: status=\(f.store.status.debugDescription) answer=\((input?.state ?? "-") + "|" + (input?.detail ?? ""))")
                check(input?.detail?.contains("Your answer to Claude wasn't delivered") == true, kind + " 4b: the answer's own line says it wasn't delivered (\(input?.detail ?? "none"))")
                check(f.store.status.contains("Your answer to Claude wasn't delivered"), kind + " 4b: after the Stop, the status still shows the answer's delivery notice (\(f.store.status))")
                check(!f.store.status.hasPrefix("Turn ended"), kind + " 4b: it is not replaced by \"Turn ended\"")
                check(f.ask(q, in: f.claude)?.isOpen == true && claude.entered == 1, kind + " 4b: the question stays open and the answer was never sent")
                check(f.store.conversation.draft == words, kind + " 4b: the unsent answer's words are back in the composer")
            } catch { check(false, kind + " 4b fixture error: " + error.localizedDescription) }
            if let fb { await fb.close() }

            // 4c. The connection closes while the answer is being sent (send in flight 400 ms).
            var fc: CSFixture?
            do {
                let f = try CSFixture(sql: sql); fc = f
                try await f.open(f.team)
                let chips = f.store.conversation.recipient
                let claude = f.transport("claude", in: f.team)!
                claude.delay = 400
                let q = f.question("Claude", in: f.team)
                f.store.answerAskInOwnWords(q); f.store.conversation.draft += "In flight answer"
                let before = f.sent()
                f.store.send()
                try await f.wait("answer send in flight") { claude.entered == 1 }
                f.store.disconnect()
                try await f.wait("settled after close") { !f.store.busy }
                try await Task.sleep(for: .milliseconds(700)) // the old send finishes meanwhile
                let input = f.room(f.team).messages.last { $0.author == "Jason" }
                print("OBSERVED \(kind) 4c: status=\(f.store.status.debugDescription) answer=\((input?.state ?? "-") + "|" + (input?.detail ?? "")) draft=\(f.store.conversation.draft.debugDescription)")
                check(f.store.status.contains("Delivery to Claude unconfirmed") || input?.detail?.contains("Delivery to Claude unconfirmed") == true, kind + " 4c: the outcome reads \"Delivery to Claude unconfirmed\"")
                check(input?.state == "unconfirmed", kind + " 4c: the answer is marked unconfirmed (\(input?.state ?? "none"))")
                check(f.ask(q, in: f.team)?.isOpen == true, kind + " 4c: the question stays open")
                check(f.store.conversation.draft.isEmpty && f.store.conversation.draftAskID == nil, kind + " 4c: the draft is NOT restored")
                check(f.newSends(since: before) == [f.key(f.team) + "/claude": 1], kind + " 4c: it crossed the provider boundary once, to Claude only: \(f.newSends(since: before))")
                // Reconnect and press Send on the empty composer: nothing is resent.
                f.store.connect()
                try await f.wait("reconnected") { !f.store.connecting && f.store.seats["claude"]?.state == "connected" }
                f.store.send()
                await f.settle(400)
                check(f.newSends(since: before) == [f.key(f.team) + "/claude": 1], kind + " 4c: after reconnecting, nothing is resent")
                check(f.store.conversation.recipient == chips, kind + " 4c: the chips are unchanged")
            } catch { check(false, kind + " 4c fixture error: " + error.localizedDescription) }
            if let fc { await fc.close() }

            // 4d1 and 4d2. Five rooms replying: the team room open (Eve and Claude selected,
            // Codex not), Eve's and Claude's rooms as columns, Codex's and the second Claude
            // room out of sight.
            var fd: CSFixture?
            do {
                let f = try CSFixture(sql: sql); fd = f
                try await f.open(f.claude2)
                let r5 = try await f.send("second Claude room question", in: f.claude2)
                try await f.open(f.codex)
                let r4 = try await f.send("Codex room question", in: f.codex)
                try await f.open(f.team)
                f.store.conversation.recipient = "eve,claude"
                f.store.showPanes([f.eve, f.claude])
                try await f.wait("columns ready") { !f.store.connecting && [f.eve, f.claude].allSatisfy { f.store.paneStates[$0].map { !$0.connecting && !$0.needsConnection } == true } }
                let r1 = try await f.send("team question for Eve and Claude", in: f.team)
                let r2 = try await f.send("Eve room question", in: f.eve)
                let r3 = try await f.send("Claude room question", in: f.claude)
                let requests = [f.team: r1, f.eve: r2, f.claude: r3, f.codex: r4, f.claude2: r5]
                check(f.five.allSatisfy { f.streaming($0, requests[$0]!) }, kind + " 4d: five rooms are replying")
                let chipsBefore = Dictionary(uniqueKeysWithValues: (f.five + [f.spare]).map { ($0, f.room($0).recipient) })

                // 4d1 (open room): Codex asks in the team room, where his chip is not selected.
                let q1 = f.question("Codex", in: f.team)
                var before = f.sent()
                f.store.answerAsk(q1, with: "Yes")
                try await f.wait("answer reached Codex") { f.newSends(since: before)[f.key(f.team) + "/codex"] == 1 }
                await f.settle()
                check(f.newSends(since: before) == [f.key(f.team) + "/codex": 1], kind + " 4d1: in the replying open room, only the asker (Codex) receives the answer: \(f.newSends(since: before))")
                check(f.transport("codex", in: f.team)?.texts.last?.contains(NativeRoom.currentRequestHeader + "\n" + JasonAsks.answerLine("Yes", number: 1)) == true, kind + " 4d1: Codex receives the chosen answer as Jason's request")
                check((f.five + [f.spare]).allSatisfy { f.room($0).recipient == chipsBefore[$0] }, kind + " 4d1: every room's chips are unchanged (team: \(f.room(f.team).recipient))")
                check(f.five.filter { $0 != f.team }.allSatisfy { f.streaming($0, requests[$0]!) } && f.streaming(f.team, r1), kind + " 4d1: the five rooms keep replying")
                f.transport("codex", in: f.team)?.eventHandler?(.delta("Codex answer reply")); f.transport("codex", in: f.team)?.eventHandler?(.finished(status: "completed", message: nil))
                try await f.wait("Codex's answer settles") { f.ask(q1, in: f.team)?.isOpen == false }
                check(f.ask(q1, in: f.team)?.answer?.hasSuffix("Yes") == true, kind + " 4d1: the question is answered once delivery is confirmed")

                // 4d1 (column): the same, answered in the team room shown as a column beside Eve's room.
                try await f.open(f.eve)
                f.store.showPanes([f.team, f.claude])
                try await f.wait("team column ready") { f.store.paneStates[f.team].map { !$0.connecting && !$0.needsConnection } == true }
                let q2 = f.question("Codex", in: f.team, "And the other one?")
                before = f.sent()
                f.store.answerAsk(q2, with: "No", in: f.team)
                try await f.wait("column answer reached Codex") { f.newSends(since: before)[f.key(f.team) + "/codex"] == 1 }
                await f.settle()
                check(f.newSends(since: before) == [f.key(f.team) + "/codex": 1], kind + " 4d1: answering in the team column, only Codex receives it: \(f.newSends(since: before))")
                check((f.five + [f.spare]).allSatisfy { f.room($0).recipient == chipsBefore[$0] }, kind + " 4d1: every room's chips are still unchanged")
                f.transport("codex", in: f.team)?.eventHandler?(.finished(status: "completed", message: nil))
                try await f.wait("column answer settles") { f.ask(q2, in: f.team)?.isOpen == false }

                // 4d2. A sixth room: Eve asks in Spare while the five reply.
                try await f.open(f.spare)
                let eveName = names["eve"]! // Eve's seat shows its local OpenClaw name
                let q3 = f.question(eveName, in: f.spare, "Sixth room question?")
                f.store.conversation.draft = "spare words"
                before = f.sent()
                let spareInputs = { f.room(f.spare).messages.filter { $0.author == "Jason" }.count }
                let inputsBefore = spareInputs()
                f.store.answerAsk(q3, with: "Yes")
                await f.settle()
                print("OBSERVED \(kind) 4d2 choice: status=\(f.store.status.debugDescription)")
                check(f.newSends(since: before).isEmpty && spareInputs() == inputsBefore, kind + " 4d2: the answer is blocked: nothing sent or reserved, no sixth reply starts")
                check(f.ask(q3, in: f.spare)?.isOpen == true && f.store.conversation.draft == "spare words", kind + " 4d2: the question stays open and the draft is kept")
                check(f.store.status.contains("only five rooms can reply at once") && f.store.status.contains("Your answer waits"), kind + " 4d2: the notice says plainly why (\(f.store.status))")
                check(f.five.allSatisfy { id in f.room(id).messages.contains { $0.requestId == requests[id]! && $0.author != "Jason" && $0.state == "streaming" } }, kind + " 4d2: the five rooms keep replying")
                if !sql {
                    // Own words: Send is blocked the same way and keeps the answer's draft and link.
                    f.store.answerAskInOwnWords(q3)
                    let ownDraft = f.store.conversation.draft
                    f.store.send()
                    await f.settle()
                    check(f.newSends(since: before).isEmpty && spareInputs() == inputsBefore && f.store.conversation.draft == ownDraft && f.store.conversation.draftAskID == q3, kind + " 4d2: Send with the answer in Jason's own words is blocked too; draft and question link kept")
                }
                let draftNow = f.store.conversation.draft, linkNow = f.store.conversation.draftAskID

                // A room frees up: retry becomes possible, but nothing is sent by itself.
                f.finishAll(f.codex)
                try await f.wait("Codex's room finished") { !f.store.backgroundRoomActivities.contains { $0.id == f.codex } }
                try await Task.sleep(for: .milliseconds(800))
                check(f.newSends(since: before).isEmpty && spareInputs() == inputsBefore, kind + " 4d2: a freed room does not send the answer by itself")
                check(f.ask(q3, in: f.spare)?.isOpen == true && f.store.conversation.draft == draftNow && f.store.conversation.draftAskID == linkNow, kind + " 4d2: question and draft stay intact until Jason retries")
                check(f.store.answerCapacityNotice == nil && f.store.roomCapacityNotice == nil, kind + " 4d2: the room limit no longer blocks, so a retry is possible")

                // Jason's next explicit answer delivers it exactly once, to Eve only.
                if sql { f.store.answerAsk(q3, with: "Yes") } else { f.store.send() }
                await f.settle()
                print("OBSERVED \(kind) 4d2 retry: status=\(f.store.status.debugDescription) busy=\(f.store.busy) eve=\(f.store.seats["eve"]?.state ?? "-") inputs=\(spareInputs()) last=\((f.room(f.spare).messages.last.map { $0.author + "[" + $0.state + "] " + ($0.detail ?? "") }) ?? "-") sends=\(f.newSends(since: before)) canSubmit=\(f.store.canSubmit) draft=\(f.store.conversation.draft.debugDescription) bg=\(f.store.backgroundRoomActivities.map(\.title))")
                try await f.wait("retry reached Eve") { f.newSends(since: before)[f.key(f.spare) + "/eve"] == 1 }
                await f.settle()
                check(f.newSends(since: before) == [f.key(f.spare) + "/eve": 1], kind + " 4d2: the explicit retry (\(sql ? "choice" : "Send")) reaches Eve exactly once: \(f.newSends(since: before))")
                f.transport("eve", in: f.spare)?.eventHandler?(.finished(status: "completed", message: nil))
                try await f.wait("sixth-room answer settles") { f.ask(q3, in: f.spare)?.isOpen == false }
                await f.settle()
                check(f.newSends(since: before) == [f.key(f.spare) + "/eve": 1] && f.ask(q3, in: f.spare)?.answer != nil, kind + " 4d2: the question is answered, sent once")
                if sql { check(f.store.conversation.draft == "spare words", kind + " 4d2: the choice retry left Jason's draft as it was") }
                check((f.five + [f.spare]).allSatisfy { f.room($0).recipient == chipsBefore[$0] }, kind + " 4d2: every room's chips are unchanged")
            } catch { check(false, kind + " 4d fixture error: " + error.localizedDescription) }
            if let fd { await fd.close() }
        }
        print("CombinedStage3AnswerTests: \(checks) checks, \(failures) failures; synthetic transports and fixture libraries only")
        exit(failures == 0 && checks > 0 ? 0 : 1)
    }
}
