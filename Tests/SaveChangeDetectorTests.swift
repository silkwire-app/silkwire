import Foundation

// The change detector decides what each save writes. Nothing here touches disk.
@main struct SaveChangeDetectorTests {
    static func main() throws {
        setbuf(stdout, nil)
        var checks = 0
        func check(_ value: Bool, _ label: String) throws {
            guard value else { throw NSError(domain: "SaveChangeDetectorTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "FAIL: " + label]) }
            checks += 1; print("PASS " + label)
        }
        func room(_ count: Int) -> Conversation {
            var c = Conversation()
            c.messages = (0..<count).map { Message(author: $0 % 2 == 0 ? "Jason" : "Claude", text: "Message \($0)", state: "completed") }
            return c
        }
        let firstRoom = room(3), secondRoom = room(2)
        var workspace = ConversationWorkspace(activeID: firstRoom.id, conversations: [firstRoom, secondRoom], projects: [])
        let detector = SaveChangeDetector()

        let first = try detector.changes(in: workspace)
        try check(first.messages.count == 5 && first.rooms.count == 2 && first.workspace != nil, "the first save writes everything")
        let again = try detector.changes(in: workspace)
        try check(again == first, "looking does not move the baseline")
        detector.markWritten(first)
        try check(try detector.changes(in: workspace).isEmpty, "nothing changed, nothing to write")

        // A failed write is found again.
        workspace.conversations[0].messages[1].text = "Edited"
        let edit = try detector.changes(in: workspace)
        try check(edit.messages.count == 1 && edit.messages[0].message.text == "Edited", "one edited message writes one row")
        try check(edit.rooms.isEmpty && edit.workspace == nil, "and nothing else")
        let repeated = try detector.changes(in: workspace)
        try check(repeated == edit, "an unconfirmed write is repeated next time")
        detector.markWritten(edit)
        try check(try detector.changes(in: workspace).isEmpty, "a confirmed write is not repeated")

        // Streaming, state and questions count as changes.
        let room1 = workspace.conversations[1].id
        workspace.conversations[1].messages[1].state = "streaming"
        workspace.conversations[1].messages[0].ask = JasonAsk(question: "Q", choices: [])
        let states = try detector.changes(in: workspace)
        let statesInRoom = states.messages.allSatisfy { (change: SaveChangeDetector.MessageChange) -> Bool in change.conversationID == room1 }
        try check(states.messages.count == 2 && statesInRoom, "state and question changes are written to the right room")
        detector.markWritten(states)

        // A draft is room data, not a message.
        let room0 = workspace.conversations[0].id
        workspace.conversations[0].draft = "typing"
        let draft = try detector.changes(in: workspace)
        try check(draft.messages.isEmpty && Array(draft.rooms.keys) == [room0], "a draft rewrites only its room's details")
        detector.markWritten(draft)

        // Appends, inserts and removals.
        workspace.conversations[0].messages.append(Message(author: "Eve", text: "New", state: "completed"))
        let append = try detector.changes(in: workspace)
        try check(append.messages.count == 1 && append.messages[0].position == 3, "an appended message writes one row at its place")
        detector.markWritten(append)
        let removed = workspace.conversations[0].messages.remove(at: 0)
        let removal = try detector.changes(in: workspace)
        let expectedRemoval = SaveChangeDetector.MessageRemoval(conversationID: room0, messageID: removed.id)
        try check(removal.removedMessages == [expectedRemoval], "a removed message is reported")
        try check(removal.messages.count == 3, "the messages after it are rewritten at their new places")
        detector.markWritten(removal)
        try check(try detector.changes(in: workspace).isEmpty, "removal settles")

        // A message moved between rooms is rewritten under its new room.
        let moved = workspace.conversations[1].messages.removeLast()
        workspace.conversations[0].messages.append(moved)
        let move = try detector.changes(in: workspace)
        let movedRow = move.messages.first { (change: SaveChangeDetector.MessageChange) -> Bool in change.message.id == moved.id }
        try check(movedRow?.conversationID == room0, "a moved message is written in its new room")
        try check(move.removedMessages.isEmpty, "a moved message is not also deleted")
        detector.markWritten(move)

        // Rooms.
        let gone = workspace.conversations.remove(at: 1)
        let roomRemoval = try detector.changes(in: workspace)
        let goneMessagesOnly = roomRemoval.removedMessages.allSatisfy { (removal: SaveChangeDetector.MessageRemoval) -> Bool in removal.conversationID == gone.id }
        try check(roomRemoval.removedRooms == [gone.id], "a removed room is reported")
        try check(goneMessagesOnly && roomRemoval.removedMessages.count == gone.messages.count, "and its messages")
        detector.markWritten(roomRemoval)
        workspace.activeID = UUID()
        let active = try detector.changes(in: workspace)
        try check(active.workspace != nil && active.rooms.isEmpty && active.messages.isEmpty, "switching rooms writes only the workspace details")
        detector.markWritten(active)
        detector.reset()
        let total = workspace.conversations.reduce(0) { (sum: Int, c: Conversation) -> Int in sum + c.messages.count }
        try check(try detector.changes(in: workspace).messages.count == total, "reset forces a full write")

        // Room order (outside Codex finding 1).
        let orderBase = room(1), orderOther = room(1)
        var ordered = ConversationWorkspace(activeID: orderBase.id, conversations: [orderBase, orderOther], projects: [])
        let orderDetector = SaveChangeDetector()
        orderDetector.markWritten(try orderDetector.changes(in: ordered))
        ordered.conversations.swapAt(0, 1)
        let swapped = try orderDetector.changes(in: ordered)
        try check(swapped.roomOrder == [orderOther.id, orderBase.id], "room reorder is reported")
        try check(swapped.messages.isEmpty && swapped.rooms.isEmpty, "a reorder writes only the order")
        orderDetector.markWritten(swapped)
        try check(try orderDetector.changes(in: ordered).isEmpty, "a written reorder settles")
        let inserted = room(1)
        ordered.conversations.insert(inserted, at: 1)
        let insertion = try orderDetector.changes(in: ordered)
        try check(insertion.roomOrder == [orderOther.id, inserted.id, orderBase.id] && insertion.rooms.keys.contains(inserted.id), "an inserted room is written with the new order")
        orderDetector.markWritten(insertion)
        ordered.conversations.remove(at: 0)
        let dropped = try orderDetector.changes(in: ordered)
        try check(dropped.roomOrder == [inserted.id, orderBase.id] && dropped.removedRooms == [orderOther.id], "a removed room updates the order")
        orderDetector.markWritten(dropped)
        let failedOrder = ordered
        ordered.conversations.swapAt(0, 1)
        let unconfirmed = try orderDetector.changes(in: ordered)
        try check(unconfirmed.roomOrder != nil && (try orderDetector.changes(in: ordered)).roomOrder == unconfirmed.roomOrder, "an unconfirmed reorder is found again")
        try check(try orderDetector.changes(in: failedOrder).isEmpty, "and the old order still counts as saved")

        // Large attachments are compared, not re-encoded (outside Codex finding 2).
        let big12 = 12 * 1024 * 1024
        var heavyRooms: [Conversation] = []
        for index in 0..<30 {
            var heavy = room(20)
            heavy.draftAttachments = [Attachment(name: "draft\(index).png", mimeType: "image/png", data: Data(repeating: UInt8(index), count: big12))]
            if index % 3 == 0 { heavy.queuedAttachments = [Attachment(name: "queued\(index).png", mimeType: "image/png", data: Data(repeating: UInt8(index + 1), count: big12 / 4))] }
            heavyRooms.append(heavy)
        }
        var heavyWorkspace = ConversationWorkspace(activeID: heavyRooms[0].id, conversations: heavyRooms, projects: [])
        let heavyDetector = SaveChangeDetector()
        heavyDetector.markWritten(try heavyDetector.changes(in: heavyWorkspace))
        var clock = Date()
        let idle = try heavyDetector.changes(in: heavyWorkspace)
        let idleSeconds = Date().timeIntervalSince(clock)
        print(String(format: "TIME idle scan, thirty 12 MiB drafts: %.3f s", idleSeconds))
        try check(idle.isEmpty, "an idle scan with large drafts finds nothing")
        try check(idleSeconds < 0.2, "an idle scan with large drafts is fast")
        heavyWorkspace.conversations[4].messages[19].text += " streamed words"
        heavyWorkspace.conversations[4].messages[19].state = "streaming"
        clock = Date()
        let streamingHeavy = try heavyDetector.changes(in: heavyWorkspace)
        let streamingSeconds = Date().timeIntervalSince(clock)
        print(String(format: "TIME streaming edit beside thirty 12 MiB drafts: %.3f s", streamingSeconds))
        try check(streamingHeavy.messages.count == 1 && streamingHeavy.rooms.isEmpty, "a streaming edit beside large drafts writes one row and no room")
        try check(streamingSeconds < 0.2, "a streaming edit beside large drafts is fast")
        heavyDetector.markWritten(streamingHeavy)
        heavyWorkspace.conversations[4].draftAttachments[0].data[0] ^= 0xFF
        let draftEdit = try heavyDetector.changes(in: heavyWorkspace)
        try check(Array(draftEdit.rooms.keys) == [heavyWorkspace.conversations[4].id] && draftEdit.messages.isEmpty, "a changed draft attachment rewrites only its room")
        heavyDetector.markWritten(draftEdit)
        heavyWorkspace.conversations[3].queuedAttachments = nil
        let queuedEdit = try heavyDetector.changes(in: heavyWorkspace)
        try check(Array(queuedEdit.rooms.keys) == [heavyWorkspace.conversations[3].id], "a cleared queued attachment rewrites only its room")
        heavyDetector.markWritten(queuedEdit)
        try check(try heavyDetector.changes(in: heavyWorkspace).isEmpty, "attachment changes settle")
        heavyWorkspace.conversations = []

        // Cost: a library about the size of Jason's (Nov 7 measurement: ~2.2 s to encode).
        let rooms = (0..<120).map { _ in room(400) }
        var big = ConversationWorkspace(activeID: rooms[0].id, conversations: rooms, projects: [])
        let timer = SaveChangeDetector()
        timer.markWritten(try timer.changes(in: big))
        big.conversations[7].messages[399].text += " more streamed words"
        let start = Date()
        let streamed = try timer.changes(in: big)
        let seconds = Date().timeIntervalSince(start)
        print(String(format: "TIME one streamed edit in 48,000 messages: %.3f s", seconds))
        try check(streamed.messages.count == 1 && streamed.rooms.isEmpty, "one streamed edit in a big library is one row")
        try check(seconds < 0.5, "finding it is well under the old whole-library save")
        print("SaveChangeDetectorTests: \(checks) checks passed")
    }
}
