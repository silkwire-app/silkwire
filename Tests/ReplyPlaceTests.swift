import AppKit
import Foundation

// Beta 16, reply place: where a reply goes in the saved room when it resumes after a tool. The app's
// own store and room broker, a synthetic library, teammates' words from this file. Counts every move
// of every reply, by ID, after every change; then the same rule in the rooms' second write path
// (RoomWriteRouter).

@MainActor private final class OrderTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [(request: String, text: String)] = []
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-order-" + UUID().uuidString, started: false); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { prompts.append((requestID.lowercased(), text)) }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
    func say(_ text: String) { eventHandler?(.delta(text)) }
    func end() { eventHandler?(.finished(status: "completed", message: nil)) }
}

@MainActor private final class OrderLibrary: RoomConversationAccess {
    var rooms: [UUID: Conversation] = [:]
    func savedConversation(_ id: UUID) -> Conversation? { rooms[id] }
    @discardableResult func updateConversation(_ id: UUID, _ change: (inout Conversation) -> Void) -> Bool {
        guard var room = rooms[id] else { return false }
        change(&room); rooms[id] = room; return true
    }
}

@main @MainActor struct ReplyPlaceTests {
    static var checks = 0, failures = 0
    static func check(_ value: Bool, _ label: String) {
        checks += 1
        if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
    }
    static func wait(_ label: @autoclosure () -> String, _ ready: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while !ready() { guard Date() < deadline else { throw nativeFailure("Timed out: " + label()) }; try await Task.sleep(for: .milliseconds(5)) }
    }
    static let opening = "Let me look at the code before I answer."
    /// A workspace request in the same answer as prose: refused, and the reply goes on.
    static let list = #"<<WORK_PROJECT {"action":"list","path":""}>>"#
    /// A read that stands alone: it is answered, and adds no words.
    static let read = #"<<READ_PROJECT {"action":"room_search","query":"earlier"}>>"#
    /// A read of a folder this room doesn't have: refused before any words.
    static let refused = #"<<READ_PROJECT {"action":"read","folderId":"00000000-0000-4000-8000-000000000001","path":"secret.txt"}>>"#

    @MainActor private final class Room {
        let root: URL, store: ConversationStore, id: UUID
        var made: [String: [OrderTransport]] = [:]
        init(root: URL) throws {
            self.root = root
            let env = WorkspaceEnvironment(staging: true, library: root)
            var take: ((String, OrderTransport) -> Void)?
            store = ConversationStore(directory: root, transportFactory: { agent, _ in let t = OrderTransport(); take?(agent, t); return t }, environment: env, workspaceSandbox: env, sqlite: false)
            guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
            id = store.conversation.id
            take = { [weak self] agent, transport in self?.made[agent, default: []].append(transport) }
        }
        static func fresh() throws -> Room {
            let root = SilkwireTemporary.directory.appendingPathComponent("reply-order-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
            var room = Conversation(); room.projectID = project.id; room.title = "Breakroom"; room.recipient = "codex"; room.roomMembers = project.participants
            room.messages = [Message(author: "Jason", text: "An earlier question.", state: "sent"), Message(author: "Claude", text: "An earlier answer.", state: "completed")]
            var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: {
                var p = WorkspacePreferences(); p.completionChime = false; p.grok.created = false; p.chimeIn = false; p.readFirst = false; p.openFloor = true; return p
            }())
            workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
            return try Room(root: root)
        }
        func connect() async throws {
            store.connect()
            try await ReplyPlaceTests.wait("connected") { !store.connecting && ["eve", "claude", "codex"].allSatisfy { store.seats[$0]?.state == "connected" } }
        }
        var messages: [Message] { store.conversation.messages }
        func message(_ id: UUID) -> Message? { messages.first { $0.id == id } }
        func fromEnd(_ id: UUID) -> Int { messages.firstIndex { $0.id == id }.map { messages.count - 1 - $0 } ?? -1 }
        func post(_ text: String) -> UUID { let new = Message(author: "Claude", text: text, state: "completed"); store.updateConversation(id) { $0.messages.append(new) }; return new.id }
        func ask(_ words: String) async throws -> (request: String, reply: UUID, seat: OrderTransport) {
            store.conversation.recipient = "codex"; store.conversation.draft = words
            guard store.canSend else { throw nativeFailure("can't send: \(store.status)") }
            store.send()
            guard let request = messages.last(where: { $0.author == "Jason" && $0.text == words })?.requestId, let reply = messages.last(where: { $0.requestId == request && $0.author == "Codex" })?.id else { throw nativeFailure("no request") }
            try await ReplyPlaceTests.wait("codex has it") { seat(request) != nil }
            return (request, reply, seat(request)!)
        }
        func seat(_ request: String) -> OrderTransport? { made["codex"]?.last { $0.prompts.contains { $0.request == request.lowercased() } } }
        /// Words from the teammate, in the library before this returns.
        func say(_ seat: OrderTransport, _ text: String) async throws { seat.say(text); try await Task.sleep(for: .milliseconds(160)) }
        /// A tool request, and Silkwire's answer to it.
        func tool(_ seat: OrderTransport, _ request: String = ReplyPlaceTests.list) async throws {
            let before = seat.prompts.count
            seat.say(request); seat.end()
            try await ReplyPlaceTests.wait("the tool is answered; \(messages.last { $0.author == "Codex" }.map { "\($0.state): \($0.detail ?? "-") / \($0.workspaceNotice ?? "-") / \($0.text)" } ?? "")") { seat.prompts.count == before + 1 }
            try await Task.sleep(for: .milliseconds(60))
        }
        func done() { store.shutdown(); try? FileManager.default.removeItem(at: root) }
    }

    static func main() async throws {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)

        // One tool, others posting meanwhile.
        do {
            let room = try Room.fresh(); try await room.connect()
            let (_, reply, seat) = try await room.ask("One tool.")
            try await room.say(seat, opening + "\n\n")
            let picture = Attachment(name: "kept.txt", mimeType: "text/plain", data: Data("kept".utf8)), shown = room.message(reply)?.createdAt
            room.store.updateConversation(room.id) { r in let i = r.messages.firstIndex { $0.id == reply }!; r.messages[i].attachments = [picture]; r.messages[i].workspaceNotice = "A refusal it was shown." }
            try await room.tool(seat)
            let later = [room.post("Posted one."), room.post("Posted two.")]
            check(room.fromEnd(reply) == 2 && room.message(reply)?.text.hasPrefix(opening) == true, "a tool request alone moves nothing, and the opening words stay")
            try await room.say(seat, "The answer")
            check(room.fromEnd(reply) == 0 && Array(room.messages.suffix(3).map(\.id)) == later + [reply], "its first new words take it below what was posted meanwhile")
            let moved = room.messages[room.messages.count - 1]
            check(moved.text == opening + "\n\nThe answer" || moved.text == opening + "\n\n\n\nThe answer", "with its opening words above the new ones (\(moved.text.debugDescription))")
            check(moved.attachments?.map(\.id) == [picture.id] && moved.workspaceNotice?.contains("A refusal it was shown.") == true, "its attachment and its notice come with it (\(moved.workspaceNotice ?? "no notice"))")
            let times = room.messages.compactMap(\.createdAt)
            check(moved.createdAt ?? .distantPast > shown ?? .distantFuture && zip(times, times.dropFirst()).allSatisfy { $0 <= $1 }, "it shows the time it resumed, so times still run down the room")
            let third = room.post("Posted three.")
            try await room.say(seat, " goes on.")
            check(room.fromEnd(reply) == 1 && room.messages.last?.id == third, "later words don't move it again")
            seat.end(); try await wait("done") { room.message(reply)?.state == "completed" }
            check(room.fromEnd(reply) == 1 && room.messages.filter { $0.id == reply }.count == 1, "nor does finishing")
            room.done()
        }
        // Nothing newer: it stays, with the time its opening words were shown.
        do {
            let room = try Room.fresh(); try await room.connect()
            let (_, reply, seat) = try await room.ask("Nothing newer.")
            try await room.say(seat, opening); let shown = room.message(reply)?.createdAt, order = room.messages.map(\.id)
            try await room.tool(seat); try await room.say(seat, "The answer.")
            check(room.messages.map(\.id) == order && room.message(reply)?.createdAt == shown, "with nothing newer below it, a resumed reply stays as it was")
            seat.end(); try await wait("done") { room.message(reply)?.state == "completed" }
            room.done()
        }
        // Two tools, others posting between them.
        do {
            let room = try Room.fresh(); try await room.connect()
            let (_, reply, seat) = try await room.ask("Two tools.")
            var last = 0, moves = 0
            func look() { let now = room.fromEnd(reply); if now < last { moves += 1 }; last = now }
            try await room.say(seat, opening + "\n\n"); look()
            try await room.tool(seat); _ = room.post("Between one."); look()
            try await room.say(seat, "Part two."); look()
            check(moves == 1 && last == 0, "after the first tool it moves once")
            try await room.say(seat, " More of it."); look(); _ = room.post("Between two."); look()
            try await room.tool(seat); look(); _ = room.post("Between three."); look()
            check(moves == 1 && last == 2, "the second tool request doesn't move it")
            for word in ["Part", " three", " ends", " here."] { try await room.say(seat, word); look() }
            check(moves == 2 && last == 0, "after the second tool it moves once more (\(moves) moves)")
            seat.end(); try await wait("done") { room.message(reply)?.state == "completed" }; look()
            let text = room.message(reply)?.text ?? ""
            check(moves == 2 && [opening, "Part two. More of it.", "Part three ends here."].allSatisfy { text.components(separatedBy: $0).count == 2 }, "every part is there once (\(text.debugDescription))")
            room.done()
        }
        // Two tools in a row: the first adds no words.
        do {
            let room = try Room.fresh(); try await room.connect()
            let (_, reply, seat) = try await room.ask("Quiet tools.")
            try await room.say(seat, opening); try await room.tool(seat); _ = room.post("Newer.")
            try await room.tool(seat, read)
            check(room.fromEnd(reply) == 1, "a tool request that adds no words moves nothing")
            try await room.say(seat, "Now the answer.")
            check(room.fromEnd(reply) == 0, "the words after it do")
            seat.end(); try await wait("done") { room.message(reply)?.state == "completed" }
            room.done()
        }
        // A bare PASS, whole and letter by letter; and a word that only starts like one.
        for pieces in [["PASS"], ["P", "A", "SS."]] {
            let room = try Room.fresh(); try await room.connect()
            let (_, reply, seat) = try await room.ask("Pass.")
            try await room.say(seat, opening); try await room.tool(seat); _ = room.post("Newer.")
            for piece in pieces { try await room.say(seat, piece) }
            let before = room.fromEnd(reply)
            seat.end(); try await wait("done") { room.message(reply)?.state == "completed" }
            check(before == 1 && room.fromEnd(reply) == 1 && room.message(reply)?.text.hasPrefix(opening) == true, "a bare PASS after the opening words moves nothing (\(pieces))")
            room.done()
        }
        do {
            let room = try Room.fresh(); try await room.connect()
            let (_, reply, seat) = try await room.ask("Passing.")
            try await room.say(seat, opening); try await room.tool(seat); _ = room.post("Newer.")
            try await room.say(seat, "Pass"); let early = room.fromEnd(reply)
            try await room.say(seat, "ing this along.")
            check(early == 1 && room.fromEnd(reply) == 0 && room.message(reply)?.text.hasSuffix("Passing this along.") == true, "words that only start like PASS move it once they are more than that")
            seat.end(); try await wait("done") { room.message(reply)?.state == "completed" }
            room.done()
        }
        // Repeating the opening words isn't new words.
        do {
            let room = try Room.fresh(); try await room.connect()
            let (_, reply, seat) = try await room.ask("Repeats.")
            try await room.say(seat, opening); try await room.tool(seat); _ = room.post("Newer.")
            try await room.say(seat, opening); let early = room.fromEnd(reply)
            try await room.say(seat, " And now the answer."); let moved = room.fromEnd(reply)
            seat.end(); try await wait("done") { room.message(reply)?.state == "completed" }
            check(early == 1 && moved == 0 && room.message(reply)?.text == opening + " And now the answer.", "repeated opening words are shown once and don't move it; the new ones do")
            room.done()
        }
        // A refusal before any words.
        do {
            let room = try Room.fresh(); try await room.connect()
            let (_, reply, seat) = try await room.ask("Refused first.")
            try await room.tool(seat, refused)
            check(room.message(reply)?.text.isEmpty == true && room.message(reply)?.workspaceNotice != nil, "a refusal before any words shows on the empty reply")
            let notice = room.message(reply)?.workspaceNotice
            _ = room.post("Newer.")
            try await room.say(seat, "First"); let moved = room.fromEnd(reply); _ = room.post("Newer still.")
            try await room.say(seat, " words.")
            seat.end(); try await wait("done") { room.message(reply)?.state == "completed" }
            check(moved == 0 && room.fromEnd(reply) == 1, "its first words take it to the end, once")
            check(room.message(reply)?.workspaceNotice == notice && room.message(reply)?.text == "First words.", "with the refusal still on it")
            room.done()
        }
        // A newer message that shows only a refusal is a newer visible message.
        do {
            var rows = [Message(author: "Codex", text: "Words", state: "streaming"), Message(author: "Eve", text: "", state: "streaming")]
            rows[1].workspaceNotice = "Refused."
            TranscriptFlow.placeFirstWords(&rows, at: 0, agentNames: ["Codex", "Eve"])
            check(rows.map(\.author) == ["Eve", "Codex"], "a newer reply showing only a refusal counts as newer")
        }
        // Silkwire quits in the middle of a resumed reply.
        do {
            let room = try Room.fresh(); try await room.connect()
            let (request, reply, seat) = try await room.ask("Restart.")
            try await room.say(seat, opening); try await room.tool(seat); let post = room.post("Newer.")
            try await room.say(seat, "Half the answer")
            let order = room.messages.map(\.id); _ = await room.store.saveDurably()
            // The library as it was on disk while the reply was still being written.
            let copy = SilkwireTemporary.directory.appendingPathComponent("reply-order-restart-" + UUID().uuidString)
            try FileManager.default.copyItem(at: room.root, to: copy)
            room.done()
            let again = try Room(root: copy)
            check(again.messages.map(\.id) == order && again.messages.last?.id == reply && again.messages.dropLast().last?.id == post, "after a restart it is where it was: at the end")
            let text = again.message(reply)?.text ?? ""
            check(text.hasPrefix(opening) && text.hasSuffix("Half the answer") && again.message(reply)?.state == "unconfirmed", "with its opening words and the half it had (\(again.message(reply)?.state ?? "gone"))")
            try await again.connect()
            let newer = again.post("Posted after the restart.")
            again.made["codex"]?.last?.eventHandler?(.recovery(requestID: request.lowercased(), status: "completed", text: "Half the answer and the rest."))
            try await wait("recovered") { again.message(reply)?.state == "completed" }
            let whole = again.message(reply)?.text ?? ""
            check(whole.hasPrefix(opening) && whole.hasSuffix("and the rest.") && whole.components(separatedBy: opening).count == 2, "the recovered answer keeps the opening words, once (\(whole.debugDescription))")
            check(again.messages.last?.id == newer, "and recovering it doesn't move it")
            again.done()
        }

        // The second copy of the rule.
        do {
            let library = OrderLibrary(), router = RoomWriteRouter(owners: RoomOwners(), runs: RoomRunLedger(), access: library)
            var conversation = Conversation(); conversation.recipient = "codex"; let id = conversation.id; library.rooms[id] = conversation
            router.owners.show(id); router.owners.owner(id)?.seats["codex"]?.state = "connected"
            let request = router.beginMessage(room: id, text: "Go", fromDraft: false, participants: ["claude", "codex"])!
            router.dispatchSaved(room: id, request: request, stored: true)
            let token = router.owners.owner(id)!.generation
            func send(_ type: String, _ more: [String: Any] = [:]) { router.receive(more.merging(["type": type, "agent": "codex", "requestId": request]) { a, _ in a }, room: id, generation: token); router.flushDeltas(room: id) }
            func fromEnd() -> Int { let all = library.rooms[id]!.messages; return all.count - 1 - all.firstIndex { $0.author == "Codex" }! }
            func post() { library.rooms[id]!.messages.append(Message(author: "Claude", text: "Newer.", state: "completed")) }
            send("started"); send("delta", ["text": opening]); post()
            send("replace", ["text": opening + " (tidied)"])
            check(fromEnd() == 1, "router: rewriting the same part moves nothing")
            send("replace", ["text": opening + "\n\nNew words", "resumed": true])
            check(fromEnd() == 0, "router: the first new words after a tool take it to the end")
            post(); send("delta", ["text": " and more"])
            check(fromEnd() == 1, "router: later words don't")
            send("finished", ["status": "completed"])
            check(fromEnd() == 1 && library.rooms[id]!.messages.first { $0.author == "Codex" }?.text == opening + "\n\nNew words and more", "router: nor does finishing, and every word is there")
        }
        print("ReplyPlaceTests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
