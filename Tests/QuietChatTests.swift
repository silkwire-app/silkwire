import Foundation

/// Quiet chat (stage 2a): which lines hide by default, and which turns earn unread/badge/chime.
@main struct QuietChatTests {
    @MainActor static func main() {
        var failures = 0, count = 0
        func check(_ condition: Bool, _ name: String) {
            count += 1
            if condition { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)") }
        }
        func receipt(_ status: String, exit: Int) -> String {
            """
            ## Staging work · Claude · review

            Task: Quiet chat
            Branch: silkwire/ABC123

            ### Command
            swift Scripts/test.swift QuietChatTests
            Status: \(status) · exit \(exit)

            Task finished.
            """
        }
        let clean = Message(author: "Builder", text: receipt("passed", exit: 0), state: "completed")
        let failing = Message(author: "Builder", text: receipt("failed", exit: 1), state: "completed")
        let stopped = Message(author: "Builder", text: receipt("failed", exit: 1), state: "stopped")
        let interrupted = Message(author: "Builder", text: receipt("passed", exit: 0), state: "interrupted")
        let running = Message(author: "Builder", text: receipt("passed", exit: 0), state: "streaming")
        check(BuilderSummary.parse(clean.text).headline(messageState: clean.state) == "Ready for review", "fixture: the clean receipt reads as Ready for review")
        check(BehindTheScenes.hides(clean), "a build that finished cleanly is hidden by default")
        check(!BehindTheScenes.hides(failing), "a build with a failed command stays visible")
        check(!BehindTheScenes.hides(stopped), "a stopped build with failures stays visible")
        check(!BehindTheScenes.hides(interrupted), "an interrupted build stays visible")
        check(!BehindTheScenes.hides(running), "a running build stays visible (its Stop button too)")

        let pass = Message(author: "Codex", text: ConversationStore.passedText, state: "completed", detail: "Passed")
        let reply = Message(author: "Eve", text: "Here is the plan.", state: "completed")
        let everyone = Message(author: "Silkwire", text: BackgroundJobText.everyonePassed, state: "completed", detail: BackgroundJobText.everyonePassedDetail)
        check(pass.isPassReceipt, "an explicit pass is a receipt-only transcript entry")
        check(BehindTheScenes.hides(everyone), "'Everyone passed' is hidden")
        check(!BehindTheScenes.hides(reply), "a real reply always shows")
        let failed = Message(author: "Claude", text: "Lost connection", state: "failed", detail: "Lost connection")
        check(!BehindTheScenes.hides(failed), "an error reply always shows")

        var room = Conversation()
        var savedPass = pass
        savedPass.requestId = "round"; savedPass.unread = true
        var actualReply = reply
        actualReply.requestId = "round"
        let user = Message(author: "Jason", text: "Discuss", state: "sent", requestId: "round")
        room.messages = [user, savedPass, actualReply]
        check(ReadMarks.unreadCount([savedPass]) == 0, "a legacy flag never makes a pass unread")
        check(SearchHit.find(in: room.messages, query: "nothing new").isEmpty, "Find never returns an invisible pass receipt")
        let summary = RoomReplySummary(conversation: room)
        check(summary?.replied == ["Eve"] && summary?.passed == ["Codex"], "success details distinguish replies from passes")
        room.messages = [user, savedPass]
        check(RoomReplySummary(conversation: room)?.everyonePassed == true, "all passes get one quiet completion summary")
        var failedPass = savedPass
        failedPass.state = "unconfirmed"
        room.messages.append(failedPass)
        check(!failedPass.isPassReceipt && RoomReplySummary(conversation: room) == nil, "a failed or unconfirmed pass-shaped message remains a failure")

        check(!ConversationStore.isSubstantiveTurn([pass, pass]), "an all-Pass turn earns no unread, badge or chime")
        check(!ConversationStore.isSubstantiveTurn([]), "a silent turn earns no unread, badge or chime")
        check(ConversationStore.isSubstantiveTurn([pass, reply]), "one real reply makes the turn count")
        check(ConversationStore.isSubstantiveTurn([failed]), "a failed reply still counts (it needs Jason)")

        print("QuietChatTests: \(count) checks, \(failures) failures")
        if failures > 0 { exit(1) }
        print("SUITE PASS: QuietChatTests")
    }
}
