import Foundation

// Jason's room-history cap (Nov 14). Synthetic messages and a temporary library only.
// Covers Eve's acceptance criteria: nothing lost, never mid-exchange, originals retrievable
// after a reload, and archived messages leave the live room.
@main struct RoomHistoryCapTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL " + label) }
        }
        func room(_ count: Int) -> [Message] {
            (0..<count).map { Message(author: $0 % 10 == 0 ? "Jason" : "Codex", text: "Synthetic message \($0)", state: "completed") }
        }

        // Pure rule
        check(RoomHistoryCap.batch(room(149)) == 0, "under the trigger nothing moves")
        check(RoomHistoryCap.batch(room(150)) == 50, "at 150 the oldest 50 move (an exchange starts there), leaving 100")
        check(RoomHistoryCap.batch(room(155)) == 50, "the cut moves back to where an exchange starts, never mid-exchange")
        check(RoomHistoryCap.batch(room(400)) == 300, "a long room is trimmed to 100 in one go")
        var streaming = room(160); streaming[30].state = "streaming"
        check(RoomHistoryCap.batch(streaming) == 30, "archiving stops before a message still arriving, at an exchange start")
        var early = room(160); early[10].state = "queued"
        check(RoomHistoryCap.batch(early) == 0, "a batch smaller than 25 waits instead")
        var asked = room(160); asked[40].ask = JasonAsk(question: "Ship it?", choices: ["Yes", "No"])
        check(RoomHistoryCap.batch(asked) == 40, "an open question stays in the live room with its whole exchange")
        var answered = room(160); answered[40].ask = JasonAsk(question: "Ship it?", choices: ["Yes"], answer: "Yes")
        check(RoomHistoryCap.batch(answered) == 60, "an answered question can be archived")
        var mid = room(160); mid[45].ask = JasonAsk(question: "Q?", choices: ["A"])
        check(RoomHistoryCap.batch(mid) == 40, "a question in mid-exchange keeps that whole exchange (from message 40) live")
        // Eve: Claude asks at 58 and Jason's answer is message 60, exactly where the count would cut.
        var qa = room(160)
        qa[58] = Message(author: "Claude", text: "Which?", state: "completed"); qa[58].ask = JasonAsk(question: "Which one?", choices: ["A"], answer: "A")
        qa[60] = Message(author: "Jason", text: JasonAsks.opening(author: "Claude", question: "Which one?") + "A", state: "sent")
        check(RoomHistoryCap.batch(qa) == 50, "never cuts at Jason's answer: the question and its answer stay together")
        // Codex (318B86C9): Claude asks at 35, two more exchanges follow, Jason answers at 62.
        var far = room(160)
        far[35] = Message(author: "Claude", text: "Which?", state: "completed"); far[35].ask = JasonAsk(question: "Which one, later?", choices: ["B"], answer: "B")
        far[62] = Message(author: "Jason", text: JasonAsks.opening(author: "Claude", question: "Which one, later?") + "B", state: "sent")
        check(RoomHistoryCap.batch(far) == 30, "a question answered several exchanges later is never split from its answer")
        // Codex (1E0B2B2F): the same question asked at 75 and again at 95; Jason's answer at 112
        // could belong to either, so neither may be cut away from it.
        var twin = room(200)
        for i in [75, 95] { twin[i] = Message(author: "Claude", text: "Again?", state: "completed"); twin[i].ask = JasonAsk(question: "Ship it?", choices: ["Yes"], answer: i == 75 ? "Yes" : nil) }
        twin[95].ask?.dismissed = true
        twin[112] = Message(author: "Jason", text: JasonAsks.opening(author: "Claude", question: "Ship it?") + "Yes", state: "sent")
        check(RoomHistoryCap.batch(twin) == 70, "identical earlier questions: every one an answer could belong to stays with it")
        let cutRoom = room(400); let n = RoomHistoryCap.batch(cutRoom)
        check(cutRoom[n].author == "Jason" && n > 0, "every batch ends exactly where one of Jason's messages begins")

        // Store: move, link, reload
        let root = SilkwireTemporary.directory.appendingPathComponent("room-cap-\(UUID())")
        let store = ConversationStore(directory: root)
        let original = room(170)
        store.conversation.title = "Collab"
        store.conversation.messages = original
        let liveID = store.conversation.id
        store.capRoomHistoryIfIdle()
        let archiveID = store.conversation.archiveRoomID
        check(archiveID != nil, "the live room links its archive room")
        check(store.conversation.messages.count == 101, "100 messages stay live, plus one note")
        check(store.conversation.messages.first?.author == "Silkwire" && store.conversation.messages.first?.detail == RoomHistoryCap.noteDetail, "a note at the top says where the history went")
        check(Array(store.conversation.messages.dropFirst()).map(\.id) == original.suffix(100).map(\.id), "the newest 100 stay, in order")
        precondition(store.save())
        // What is on disk, read back independently of the store.
        func saved() throws -> [Conversation] { try JSONDecoder().decode(ConversationWorkspace.self, from: Data(contentsOf: root.appendingPathComponent("workspace.json"))).conversations }
        let disk = try saved()
        let live = disk.first { $0.id == liveID }
        let archive = disk.first { $0.id == archiveID }
        check(archive?.archived == true && archive?.title == "Collab · earlier", "on disk the archive room exists, archived and named")
        check(archive?.messages.map(\.id) == original.prefix(70).map(\.id), "on disk the archive holds the oldest 70, in order")
        check(live?.archiveRoomID == archiveID, "on disk the live room still points at its archive")
        let allIDs = (live?.messages ?? []).map(\.id) + (archive?.messages ?? []).map(\.id)
        check(Set(original.map(\.id)).isSubset(of: Set(allIDs)) && allIDs.count == Set(allIDs).count, "every original message is saved exactly once")
        check(archive?.messages.first?.text == "Synthetic message 0", "archived text is unchanged")

        // A second batch joins the same archive room
        store.conversation.messages += room(60)
        store.capRoomHistoryIfIdle()
        precondition(store.save())
        let disk2 = try saved()
        let rooms = disk2.filter { $0.title == "Collab · earlier" }
        check(rooms.count == 1, "later batches reuse the same archive room")
        check(rooms.first?.messages.count == 70 + 61, "the second batch is appended (including the first note)")
        check(disk2.first { $0.id == liveID }?.messages.count == 101, "the live room is back to 100 plus a note")
        store.shutdown()

        // Same move on SQLite storage (what Staging uses); checked from outside by the runner.
        if let keep = ProcessInfo.processInfo.environment["ROOM_CAP_SQLITE_DIR"] {
            let sql = ConversationStore(directory: URL(fileURLWithPath: keep), sqlite: true)
            sql.conversation.title = "SQL room"
            sql.conversation.messages = room(170)
            sql.capRoomHistoryIfIdle()
            check(sql.storageError == nil && sql.save(), "SQLite save of a capped room succeeds")
            sql.shutdown()
        }

        // Busy rooms are left alone
        let busy = ConversationStore(directory: root.appendingPathComponent("busy"))
        busy.conversation.messages = room(200)
        busy.busy = true
        busy.capRoomHistoryIfIdle()
        check(busy.conversation.messages.count == 200 && busy.conversation.archiveRoomID == nil, "nothing moves while the team is working")
        busy.busy = false
        busy.shutdown()
        try? FileManager.default.removeItem(at: root)

        print(failures == 0 ? "PASS: RoomHistoryCapTests \(checks) checks" : "FAIL: \(failures) of \(checks) checks")
        exit(failures == 0 ? 0 : 1)
    }
}
