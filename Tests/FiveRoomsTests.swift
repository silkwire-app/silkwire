import Foundation
import AppKit

// Five rooms replying at once, each on its own (stage 3b). Jason's usual layout: the team
// room and one-on-ones, three shown as columns and two working out of sight, with the
// same teammate (Claude) in three of them. A sixth room opens to read and write, and only
// its Send waits.
//
//  1. all five rooms send while the others reply; no Send greys out before the limit.
//  2. the same teammate in several rooms has a separate connection and session per room,
//     and each one only ever receives its own room's message.
//  3. interleaved replies land only in their own rooms.
//  4. a sixth room waits, saying so in plain words, and keeps its draft.
//  5. a provider failure (a throttled reply) ends only that room's reply; nothing is
//     resent and the other four keep replying, while that room's Send comes back.
//  6. one room's Stop stops only that room, shown or working out of sight.
//
// Synthetic transports and fixture libraries under TMPDIR only. Nothing is sent.

@MainActor private final class FRTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String, roomID: String
    var requests: [String] = []
    var stops = 0
    var closed = false
    init(agent: String, roomID: String) { self.agent = agent; self.roomID = roomID }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = saved ?? ProviderIdentity(id: "synthetic-five-" + UUID().uuidString.prefix(8), started: false); return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { requests.append(requestID) }
    func stop() async throws { stops += 1; eventHandler?(.finished(status: "interrupted", message: "Synthetic Stop")) }
    func stopPrevious() async throws {}
    func close() { closed = true }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic inspection only") }
}

@MainActor private final class FRFixture {
    let root: URL
    var store: ConversationStore!
    let team: UUID, eve: UUID, claude: UUID, codex: UUID, claude2: UUID, spare: UUID
    var five: [UUID] { [team, eve, claude, codex, claude2] }
    final class Box { var made: [FRTransport] = [] }
    let box = Box()

    init(sql: Bool) throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("FiveRooms-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var project = Project(); project.name = "Synthetic Project"; project.participants = ["eve", "claude", "codex"]
        func room(_ title: String, recipient: String, focused: String? = nil) -> Conversation {
            var value = Conversation(); value.title = title; value.projectID = project.id; value.recipient = recipient; value.focusedAgent = focused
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
            let fake = FRTransport(agent: agent, roomID: roomID); box.made.append(fake); return fake
        }, environment: environment, workspaceSandbox: environment, sqlite: sql)
        store.completionHandler = { _ in }; store.builderCompletionHandler = {}
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
        store.setBackgroundRoom(true)
    }
    func wait(_ label: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<800 { if predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw nativeFailure("Fixture timeout: " + label)
    }
    func settle() async { for _ in 0..<30 { try? await Task.sleep(for: .milliseconds(10)) } }
    func room(_ id: UUID) -> Conversation { store.savedConversation(id)! }
    func state(_ id: UUID) -> ConversationStore.RoomPaneState? { store.columnState(id) }
    func key(_ id: UUID) -> String { id.uuidString.lowercased() }
    func open(_ id: UUID) async throws {
        if store.conversation.id != id { guard store.selectConversation(id) else { throw nativeFailure("could not open " + room(id).title + ": " + store.status) } }
        if store.openRoomState.needsConnection { store.connect() }
        try await wait("ready in " + room(id).title) { !self.store.connecting && !self.store.openRoomState.needsConnection }
        await settle()
    }
    func setDraft(_ text: String, in id: UUID) { if id == store.conversation.id { store.conversation.draft = text } else { store.setDraft(text, for: id) } }
    func lastRequest(_ id: UUID) -> String? { room(id).messages.last { $0.author == "Jason" }?.requestId }
    func transports(_ request: String) -> [FRTransport] { box.made.filter { $0.requests.contains(request) } }
    func streaming(_ id: UUID, _ request: String) -> Bool { room(id).messages.contains { $0.requestId == request && $0.author != "Jason" && $0.state == "streaming" } }
    func holds(_ id: UUID, _ request: String) -> Bool { room(id).messages.contains { $0.requestId == request } }
    func send(_ text: String, in id: UUID) async throws -> String {
        setDraft(text, in: id)
        try await wait("can send in " + room(id).title) { self.state(id)?.canSend == true }
        store.send(in: id)
        guard let request = lastRequest(id), room(id).messages.contains(where: { $0.requestId == request && $0.text == text }) else { throw nativeFailure("Send reserved nothing in " + room(id).title) }
        try await wait("dispatched in " + room(id).title) { !self.transports(request).isEmpty && self.streaming(id, request) }
        return request
    }
    func emit(_ request: String, _ event: NativeAgentEvent) throws {
        let handlers = transports(request).compactMap(\.eventHandler)
        guard !handlers.isEmpty else { throw nativeFailure("No live transport for request") }
        for handler in handlers { handler(event) }
    }
    /// Every teammate in the room answers whatever it is sent until the room rests.
    func finish(_ id: UUID) async throws {
        var done = Set<String>()
        for _ in 0..<1500 {
            if room(id).messages.allSatisfy({ $0.state != "streaming" && $0.state != "queued" }) && state(id)?.busy != true { return }
            for transport in box.made where transport.roomID == key(id) && !transport.closed {
                for sent in transport.requests where !done.contains(transport.agent + sent) {
                    done.insert(transport.agent + sent)
                    transport.eventHandler?(.delta("Synthetic reply. ")); transport.eventHandler?(.finished(status: "completed", message: nil))
                }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw nativeFailure("Fixture timeout: finishing in " + room(id).title)
    }
    func close() async {
        if let store { store.completionHandler = nil; store.shutdown(); _ = await store.saveDurably() }
        store = nil
        try? FileManager.default.removeItem(at: root)
    }
}

@main struct FiveRoomsTests {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        check(ConversationStore.defaultWorkingRoomLimit == 5, "the limit is five rooms")
        check(ConversationStore.roomCountWords(5) == "five rooms" && ConversationStore.roomCountWords(1) == "one room", "the limit reads in plain words")
        for sql in [false, true] {
            let kind = sql ? "SQLite" : "JSON"
            var fixture: FRFixture?
            do {
                let f = try FRFixture(sql: sql); fixture = f
                check(f.store.workingRoomLimit == 5, kind + ": with the Staging setting on, five rooms may reply")
                // Two rooms start out of sight, then three shown as columns.
                try await f.open(f.claude2)
                let r5 = try await f.send("second Claude room: answer in French", in: f.claude2)
                try await f.open(f.codex)
                let r4 = try await f.send("Codex room question", in: f.codex)
                try await f.open(f.team)
                f.store.showPanes([f.eve, f.claude])
                try await f.wait("columns ready") { !f.store.connecting && [f.eve, f.claude].allSatisfy { f.store.paneStates[$0].map { !$0.connecting && !$0.needsConnection } == true } }
                await f.settle()
                check(Set(f.store.backgroundRoomActivities.map(\.id)) == [f.claude2, f.codex], kind + ": two rooms keep replying out of sight")
                let r1 = try await f.send("team question", in: f.team)
                let r2 = try await f.send("Eve room question", in: f.eve)
                check(f.state(f.claude)?.waits == nil && f.store.roomCapacityNotice == nil, kind + ": with four rooms replying, the fifth column doesn't wait")
                let r3 = try await f.send("first Claude room: answer in German", in: f.claude)
                let requests = [f.team: r1, f.eve: r2, f.claude: r3, f.codex: r4, f.claude2: r5]
                check(f.five.allSatisfy { f.streaming($0, requests[$0]!) }, kind + ": all five rooms are replying at once")
                check(f.store.roomCapacityNotice == nil && f.state(f.eve)?.waits == nil && f.state(f.claude)?.waits == nil, kind + ": no column shows a waiting notice while its own room replies")

                // The same teammate in three rooms: three connections, each with its room's message only.
                let claudes = f.box.made.filter { $0.agent == "claude" && !$0.requests.isEmpty }
                let claudeRooms = [f.team, f.claude, f.claude2].map(f.key)
                check(Set(claudes.map(\.roomID)) == Set(claudeRooms) && claudes.count == 3, kind + ": Claude has a separate connection in each of its three rooms")
                check(claudes.allSatisfy { t in t.requests.allSatisfy { r in f.key(requests.first { $0.value == r }?.key ?? UUID()) == t.roomID } }, kind + ": each Claude connection only ever received its own room's messages")
                check(Set(claudes.compactMap { $0.identity?.id }).count == 3, kind + ": each Claude room has its own session")
                check(f.five.allSatisfy { id in f.five.filter { $0 != id }.allSatisfy { !f.holds(id, requests[$0]!) } }, kind + ": no room holds another room's message")

                // Interleaved replies.
                for id in f.five { try f.emit(requests[id]!, .delta(f.room(id).title + " reply.")) }
                try await f.wait("five replies stream") { f.five.allSatisfy { id in f.room(id).messages.contains { $0.requestId == requests[id]! && $0.text.contains(f.room(id).title + " reply.") } } }
                check(f.five.allSatisfy { id in f.room(id).messages.filter { $0.author != "Jason" && $0.requestId != nil }.allSatisfy { m in f.five.filter { $0 != id }.allSatisfy { !m.text.contains(f.room($0).title + " reply.") } } }, kind + ": interleaved replies land only in their own rooms")

                // A sixth room waits.
                try await f.open(f.spare)
                f.store.conversation.draft = "spare words"
                let notice = f.store.roomCapacityNotice ?? ""
                check(notice.contains("only five rooms can reply at once") && notice.contains("Your draft is kept") && !f.store.canSubmit, kind + ": a sixth room's Send waits, saying why: " + notice)
                let sentBefore = f.box.made.map(\.requests.count).reduce(0, +)
                f.store.send(); await f.settle()
                check(f.store.conversation.draft == "spare words" && f.box.made.map(\.requests.count).reduce(0, +) == sentBefore, kind + ": pressing Send there sends nothing and keeps the draft")
                check(f.five.allSatisfy { f.streaming($0, requests[$0]!) }, kind + ": opening a sixth room to read stopped nothing")
                try await f.open(f.team)
                f.store.showPanes([f.eve, f.claude]); await f.settle()

                // A throttled reply ends only its own room's reply; nothing is resent.
                let eveTransport = f.transports(r2).first!
                try f.emit(r2, .finished(status: "failed", message: "Synthetic provider limit: try again later."))
                try await f.wait("Eve room settles") { !f.streaming(f.eve, r2) && f.state(f.eve)?.busy == false }
                try await Task.sleep(for: .milliseconds(300))
                check(eveTransport.requests == [r2], kind + ": the throttled room resent nothing")
                check([f.team, f.claude, f.codex, f.claude2].allSatisfy { f.streaming($0, requests[$0]!) }, kind + ": the other four rooms keep replying")
                // A provider limit leaves the healthy connection intact. Previously this fixture asked for that teammate's reconnect in that room only (so the
                // last reply is checked, never resent); Eve stays live in the team room.
                check(f.state(f.eve)?.needsConnection == false && !eveTransport.closed, kind + ": throttling keeps the same healthy Eve connection")
                check(f.store.seats["eve"]?.state == "connected" && f.state(f.claude)?.needsConnection == false && f.store.roomCapacityNotice == nil, kind + ": Eve stays connected in the team room, and no other room's Send is affected")
                try await f.wait("Eve room remains connected") { f.state(f.eve).map { !$0.connecting && !$0.needsConnection } == true }
                f.setDraft("Eve room again", in: f.eve)
                try await f.wait("Eve Send back") { f.state(f.eve)?.canSend == true }
                check(f.state(f.eve)?.waits == nil && eveTransport.requests == [r2] && f.transports(r2).count == 1, kind + ": without reconnecting, the room's own Send is back and nothing was resent")
                check([f.team, f.claude, f.codex, f.claude2].allSatisfy { f.streaming($0, requests[$0]!) }, kind + ": the other four rooms replied straight through")
                f.setDraft("", in: f.eve)

                // One room's Stop, shown and out of sight.
                let stopsBefore = f.box.made.map(\.stops)
                f.store.stop(in: f.claude)
                try await f.wait("first Claude room stopped") { !f.streaming(f.claude, r3) }
                let stopped = f.box.made.enumerated().filter { $0.element.stops > stopsBefore[$0.offset] }.map(\.element)
                check(stopped.count == 1 && stopped.first?.roomID == f.key(f.claude), kind + ": the first Claude room's Stop reached that room only")
                check([f.team, f.codex, f.claude2].allSatisfy { f.streaming($0, requests[$0]!) }, kind + ": and the second Claude room, the team room and Codex's keep replying")
                let stopsBefore2 = f.box.made.map(\.stops)
                f.store.stop(in: f.claude2)
                try await f.wait("second Claude room stopped") { !f.streaming(f.claude2, r5) }
                let stopped2 = f.box.made.enumerated().filter { $0.element.stops > stopsBefore2[$0.offset] }.map(\.element)
                check(stopped2.count == 1 && stopped2.first?.roomID == f.key(f.claude2), kind + ": a room out of sight stops on its own too")
                check([f.team, f.codex].allSatisfy { f.streaming($0, requests[$0]!) }, kind + ": the rest keep replying")

                // The rest finish in their own rooms.
                try await f.finish(f.team)
                try f.emit(r4, .finished(status: "completed", message: nil))
                try await f.wait("all rest") { f.store.backgroundRoomActivities.isEmpty && !f.store.busy }
                check(f.room(f.codex).messages.contains { $0.requestId == r4 && $0.author != "Jason" && $0.state == "completed" && $0.text.contains("Codex · one on one reply.") }, kind + ": Codex's reply finished in Codex's room")
                check(f.room(f.claude2).messages.contains { $0.requestId == r5 && $0.text.contains("Claude · second room reply.") }, kind + ": the second Claude room kept its own reply")
            } catch { check(false, kind + " fixture error: " + error.localizedDescription) }
            if let fixture { await fixture.close() }
        }
        print("FiveRoomsTests: \(checks) checks, \(failures) failures; synthetic transports and fixture libraries only")
        if failures > 0 { exit(1) }
    }
}
