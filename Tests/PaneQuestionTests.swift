import Foundation
import AppKit

// Reviewer: our Codex. Behavioral gate for questions in a live pane (Codex review 0325760C).
// Run: swift Scripts/test.swift PaneQuestionTests
//
// Room A is open in the main column; room B is a live pane beside it (store.showPanes).
// B holds an open question from Claude. Every question action names B's room ID
// (answerAsk(_:with:in:), answerAskInOwnWords(_:in:), dismissAsk(_:in:), reopenAsk(_:in:)).
// Each scenario checks that A's draft and transcript are untouched, in memory and after
// reopening the library (JSON and SQLite). Synthetic transports and fixture libraries
// under TMPDIR only; nothing real is sent.
// One scenario: SILKWIRE_PANE_QUESTION_ONLY=<answer|dismiss|own|capacity>.

@MainActor private final class PQTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let roomID: String
    var texts: [String] = []
    var requests: [String] = []
    var stops = 0
    init(_ roomID: String) { self.roomID = roomID }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = saved ?? ProviderIdentity(id: "synthetic-question-" + UUID().uuidString.prefix(8), started: false); return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { requests.append(requestID); texts.append(text) }
    func stop() async throws { stops += 1; eventHandler?(.finished(status: "interrupted", message: "Synthetic Stop")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic inspection only") }
}

@MainActor private final class PQFixture {
    let root: URL, sql: Bool
    final class Box { var values: [PQTransport] = [] }
    let box = Box()
    var store: ConversationStore!
    let a: UUID, b: UUID, c: UUID, question: UUID
    static let opening = JasonAsks.opening(author: "Claude", question: "Which route?")
    /// What a click on "Left" sends (Questions polish): the room-visible "1. Left".
    static let clickLine = JasonAsks.answerLine("Left", number: 1)
    init(sql: Bool) throws {
        self.sql = sql
        root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("PaneQuestion-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var ask = Message(author: "Claude", text: "Please choose.", state: "completed")
        ask.ask = JasonAsk(question: "Which route?", choices: ["Left", "Right"])
        question = ask.id
        var rooms: [Conversation] = [], projects: [Project] = []
        for name in ["A", "B", "C"] {
            var project = Project(); project.name = "Synthetic " + name; project.participants = ["claude"]
            var room = Conversation(); room.title = "Room " + name; room.projectID = project.id; room.recipient = "claude"
            room.messages = [Message(author: "Jason", text: name + " history", state: "sent"),
                             Message(author: "Claude", text: name + " reply", state: "completed")]
            if name == "A" { room.draft = "A draft, half written" }
            if name == "B" { room.messages.append(ask); room.draft = "B half typed" }
            projects.append(project); rooms.append(room)
        }
        a = rooms[0].id; b = rooms[1].id; c = rooms[2].id
        var workspace = ConversationWorkspace(activeID: a, conversations: rooms, projects: projects); workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        store = makeStore()
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
        store.setBackgroundRoom(true)
    }
    func makeStore() -> ConversationStore {
        let environment = WorkspaceEnvironment(staging: true, library: root), box = self.box
        let value = ConversationStore(directory: root, transportFactory: { _, id in
            let t = PQTransport(id); box.values.append(t); return t
        }, environment: environment, workspaceSandbox: environment, sqlite: sql)
        value.completionHandler = { _ in }; value.builderCompletionHandler = {}
        return value
    }
    func wait(_ label: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<800 { if predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw nativeFailure("Fixture timeout: " + label)
    }
    func connectOpenRoom(_ label: String) async throws {
        store.connect()
        try await wait(label + " connected") { !self.store.connecting && self.store.seats["claude"]?.state == "connected" }
    }
    /// A open and connected; B shown beside it as a live pane and connected.
    func open() async throws {
        try await connectOpenRoom("A")
        store.showPanes([b])
        try await wait("B pane ready") { self.store.paneStates[self.b].map { !$0.connecting && !$0.needsConnection } == true }
    }
    func texts(_ id: UUID) -> [String] { box.values.filter { $0.roomID == id.uuidString.lowercased() }.flatMap(\.texts) }
    /// Exactly one request reached room `id`'s own connection, carrying `text` (the room
    /// wraps it with its context, so the request contains it).
    func sentOnce(_ id: UUID, _ text: String) -> Bool { let t = texts(id); return t.count == 1 && t[0].contains(text) }
    /// Waits until a request has reached room `id`'s connection (dispatch follows the save).
    func delivered(_ id: UUID) async { try? await wait("delivered") { !self.texts(id).isEmpty }; try? await Task.sleep(for: .milliseconds(150)) }
    func room(_ id: UUID) -> Conversation { store.savedConversation(id)! }
    func ask() -> JasonAsk? { room(b).messages.first { $0.id == question }?.ask }
    /// What must never change in A: its draft and every message, as text and state.
    func aSnapshot() -> [String] { let r = room(a); return [r.draft] + r.messages.map { "\($0.id)|\($0.author)|\($0.text)|\($0.state)" } }
    func reopen() async throws {
        store.shutdown(); _ = await store.saveDurably()
        weak let previous = store
        store = nil
        for _ in 0..<300 { if previous == nil { break }; try await Task.sleep(for: .milliseconds(10)) }
        store = makeStore()
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
    }
    func close() async {
        if let store { store.shutdown(); _ = await store.saveDurably() }
        store = nil
        try? FileManager.default.removeItem(at: root)
    }
}

@main struct PaneQuestionTests {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let only = ProcessInfo.processInfo.environment["SILKWIRE_PANE_QUESTION_ONLY"]
        func scenario(_ name: String, _ body: (PQFixture, String) async throws -> Void) async {
            guard only == nil || only == name else { return }
            for sql in [false, true] {
                let label = name + " [" + (sql ? "SQLite" : "JSON") + "]"
                var fixture: PQFixture?
                do { let f = try PQFixture(sql: sql); fixture = f; try await body(f, label) }
                catch { check(false, label + ": " + error.localizedDescription) }
                if let fixture { await fixture.close() }
            }
        }

        await scenario("answer") { f, label in
            try await f.open()
            let before = f.aSnapshot()
            f.store.answerAsk(f.question, with: "Left", in: f.b)
            try await f.wait("B's answer accepted") { f.ask()?.answer == "Left" }
            await f.delivered(f.b)
            check(f.store.conversation.id == f.a, label + ": A stays the open room")
            check(f.sentOnce(f.b, PQFixture.clickLine), label + ": B's own connection got the answer, once")
            check(f.texts(f.a).isEmpty && f.texts(f.c).isEmpty, label + ": nothing went to A or C")
            check(f.room(f.b).messages.contains { $0.author == "Jason" && $0.text == PQFixture.clickLine }, label + ": the answer is in B's transcript")
            check(f.room(f.b).draft == "B half typed", label + ": B's draft is untouched by a choice")
            check(f.aSnapshot() == before && f.store.conversation.draft == before[0], label + ": A's draft and transcript are untouched")
            try await f.reopen()
            check(f.ask()?.answer == "Left" && f.ask()?.isOpen == false, label + ": after reopen, B's question is answered")
            check(f.aSnapshot() == before, label + ": after reopen, A's draft and transcript are untouched")
        }

        await scenario("dismiss") { f, label in
            try await f.open()
            let before = f.aSnapshot(), bCount = f.room(f.b).messages.count
            f.store.dismissAsk(f.question, in: f.b)
            check(f.ask()?.dismissed == true && f.ask()?.isOpen == false, label + ": Dismiss in B closes B's question")
            check(f.store.conversation.id == f.a && f.aSnapshot() == before, label + ": A stays open, its draft and transcript untouched")
            check(f.texts(f.b).isEmpty && f.room(f.b).messages.count == bCount, label + ": dismissing sends nothing")
            try await f.reopen()
            check(f.ask()?.dismissed == true, label + ": after reopen, B's question is still dismissed")
            check(f.aSnapshot() == before, label + ": after reopen, A is untouched")
            try await f.open()
            f.store.reopenAsk(f.question, in: f.b)
            check(f.ask()?.isOpen == true && f.ask()?.dismissed == nil, label + ": Reopen in B opens B's question again")
            check(f.store.conversation.id == f.a && f.aSnapshot() == before, label + ": reopening it leaves A untouched")
            try await f.reopen()
            check(f.ask()?.isOpen == true, label + ": after reopen, B's question is still open")
            check(f.aSnapshot() == before, label + ": after the second reopen, A is untouched")
        }

        await scenario("own") { f, label in
            try await f.open()
            let before = f.aSnapshot(), recipientA = f.store.conversation.recipient
            var flushed: UUID?
            f.store.paneComposerFlush = { id in
                flushed = id
                f.store.setDraft("B typed just now", for: id)
            }
            f.store.answerAskInOwnWords(f.question, in: f.b)
            check(flushed == f.b, label + ": Something else flushes B's own native typing buffer")
            check(f.room(f.b).draft == PQFixture.opening + "B typed just now", label + ": Something else keeps B's most recently typed words")
            f.store.paneComposerFlush = nil
            check(f.store.conversation.draft == before[0] && f.store.conversation.recipient == recipientA, label + ": A's draft and recipient are untouched")
            check(f.ask()?.isOpen == true && f.texts(f.b).isEmpty, label + ": the question stays open until the answer is sent")
            f.store.setDraft(PQFixture.opening + "Right, via the bridge", for: f.b)
            try await f.wait("B can send") { f.store.paneStates[f.b]?.canSend == true }
            f.store.send(in: f.b)
            try await f.wait("B's own-words answer accepted") { f.ask()?.answer == "Right, via the bridge" }
            await f.delivered(f.b)
            check(f.sentOnce(f.b, PQFixture.opening + "Right, via the bridge") && f.texts(f.a).isEmpty, label + ": B's Send delivers it to B only")
            check(f.store.conversation.id == f.a && f.aSnapshot() == before, label + ": A stays open, its draft and transcript untouched")
            try await f.reopen()
            check(f.ask()?.answer == "Right, via the bridge" && f.aSnapshot() == before, label + ": after reopen, B answered and A untouched")
        }

        await scenario("capacity") { f, label in
            f.store.workingRoomLimitSetting = 2 // the waiting path, with the limit lowered from five to two
            // C replies in the background, A replies in the main column: both places used.
            guard f.store.selectConversation(f.c) else { throw nativeFailure("C could not open") }
            try await f.connectOpenRoom("C")
            f.store.conversation.draft = "C working"; f.store.send()
            try await f.wait("C dispatched") { f.texts(f.c).count == 1 }
            guard f.store.selectConversation(f.a) else { throw nativeFailure("A could not open while C replies") }
            try await f.connectOpenRoom("A")
            f.store.conversation.draft = "A working"; f.store.send()
            try await f.wait("A dispatched") { f.texts(f.a).count == 1 }
            f.store.conversation.draft = "A next draft"
            f.store.showPanes([f.b])
            try await f.wait("B pane ready") { f.store.paneStates[f.b].map { !$0.connecting && !$0.needsConnection } == true }
            let before = f.aSnapshot(), bCount = f.room(f.b).messages.count
            check(f.store.paneStates[f.b]?.waits != nil, label + ": B shows that both places are in use")
            f.store.answerAsk(f.question, with: "Left", in: f.b)
            try await Task.sleep(for: .milliseconds(400))
            check(f.texts(f.b).isEmpty && f.room(f.b).messages.count == bCount, label + ": answering in B waits: nothing sent or reserved")
            check(f.ask()?.isOpen == true, label + ": B's question stays open")
            check(f.store.paneStates[f.b]?.status.contains("Your answer waits") == true, label + ": B says why, in B")
            check(f.store.status.contains("Your answer waits") == false, label + ": A's status is not B's")
            check(f.aSnapshot() == before && f.texts(f.a).count == 1, label + ": A's draft, transcript and reply are untouched")
            // Pass is a send too: in quiet B it would start a third reply.
            check(f.store.paneStates[f.b]?.canPass == false, label + ": Pass in B is off while both places are in use")
            f.store.pass(in: f.b)
            try await Task.sleep(for: .milliseconds(400))
            check(f.texts(f.b).isEmpty && f.room(f.b).messages.count == bCount && f.store.paneStates[f.b]?.status.contains("Pass waits") == true, label + ": Pass in B waits too, and B says why")
            f.store.stopBackgroundRoom(f.c)
            try await f.wait("a place frees") { f.store.paneStates[f.b]?.waits == nil }
            try await Task.sleep(for: .milliseconds(400))
            check(f.texts(f.b).isEmpty && f.ask()?.isOpen == true, label + ": a freed place never sends the answer by itself")
            f.store.answerAsk(f.question, with: "Left", in: f.b)
            try await f.wait("B's answer accepted") { f.ask()?.answer == "Left" }
            await f.delivered(f.b)
            check(f.sentOnce(f.b, PQFixture.clickLine), label + ": answering again sends it, once, to B")
            check(f.store.conversation.id == f.a && f.room(f.a).draft == "A next draft", label + ": A is still open with its draft")
            try await f.reopen()
            check(f.ask()?.answer == "Left" && f.room(f.a).draft == "A next draft", label + ": after reopen, B answered and A's draft kept")
        }

        print("PaneQuestionTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 && checks > 0 ? 0 : 1)
    }
}
