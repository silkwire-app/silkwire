import Foundation

// Jason, Nov 14: after he clicked an answer, the question kept its live buttons until the
// asker's turn ended, and the room said "Claude and Jason are replying". Synthetic messages only.
@main struct QuestionStripeTests {
    static func main() {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL " + label) }
        }
        var question = Message(author: "Claude", text: "Archive it?", state: "completed")
        question.ask = JasonAsk(question: "Archive Main Collab 2 by hand?", choices: ["Yes, archive it first", "No"])
        let opening = JasonAsks.opening(author: "Claude", question: question.ask!.question)
        var messages = [Message(author: "Jason", text: "Earlier", state: "sent"), question]
        check(JasonAsks.pendingAnswer(for: question, requestID: nil, in: messages) == nil, "no answer sent yet: the buttons stay")

        messages.append(Message(author: "Jason", text: opening + "Yes, archive it first", state: "sending", requestId: "r1"))
        check(JasonAsks.pendingAnswer(for: question, requestID: "r1", in: messages) == "Yes, archive it first", "right after the click the answer shows as on its way")
        check(JasonAskChoices.deliveringText("Yes, archive it first", to: "Claude") == "You answered: Yes, archive it first · delivering to Claude…", "the stripe says plainly where the answer is")

        var failed = messages; failed[failed.count - 1].state = "failed"
        check(JasonAsks.pendingAnswer(for: question, requestID: "r1", in: failed) == nil, "a failed answer brings the buttons back")

        var settled = messages
        JasonAsks.settle(&settled, withSent: opening + "Yes, archive it first", target: question.id, recipients: ["Claude"])
        let closed = settled.first { $0.id == question.id }!
        check(closed.ask?.isOpen == false && JasonAsks.pendingAnswer(for: closed, requestID: "r1", in: settled) == nil, "once delivered the question closes normally")

        var other = Message(author: "Codex", text: "Ship?", state: "completed")
        other.ask = JasonAsk(question: "Ship it?", choices: ["Yes"])
        let both = messages + [other]
        check(JasonAsks.pendingAnswer(for: other, requestID: nil, in: both) == nil, "an answer to one question never marks another")
        // Eve: two questions worded exactly the same. Only the one answered shows delivering.
        var twin = Message(author: "Claude", text: "Archive it?", state: "completed")
        twin.ask = question.ask
        let twins = messages + [twin]
        check(JasonAsks.pendingAnswer(for: question, requestID: "r1", in: twins) == "Yes, archive it first" && JasonAsks.pendingAnswer(for: twin, requestID: nil, in: twins) == nil, "identically worded questions: only the answered one shows delivering")

        // Codex (87A87992): the answer travels in another room's session, not the open one.
        let qid = UUID()
        check(JasonAsks.firstRequest(for: qid, in: [[("open-room", nil)], [("parked-room", qid)], []]) == "parked-room", "an answer travelling in another room is still found")
        check(JasonAsks.firstRequest(for: qid, in: [[], [], [("owned", qid)]]) == "owned", "an answer held by a room owner is found")
        check(JasonAsks.firstRequest(for: qid, in: [[("x", UUID())]]) == nil, "another question's answer never matches")
        let store = (try? String(contentsOfFile: "Sources/Silkwire/ConversationStore.swift", encoding: .utf8)) ?? ""
        check(store.contains("parkedSessions.flatMap { $0.state.outgoing.map") && store.contains("followUpOwners.owners.values.flatMap"), "the lookup covers parked rooms and room owners")
        let replying = [Message(author: "Jason", text: "Answer", state: "sending"), Message(author: "Claude", text: "Working", state: "streaming")]
        check(RoomReplyingLine.replying(in: replying) == ["Claude"], "Jason's own message is never 'Jason is replying'")
        check(RoomReplyingLine.text(busy: true, replying: RoomReplyingLine.replying(in: replying), stopping: false) == "Claude is replying", "the line names only teammates")

        print(failures == 0 ? "PASS: QuestionStripeTests \(checks) checks" : "FAIL: \(failures) of \(checks) checks")
        exit(failures == 0 ? 0 : 1)
    }
}
