import Foundation

// Quiet transcript (Jason, Nov 14): the chat holds only real messages. No bubble for a reply that
// may still be a bare Pass, no empty rows for hidden lines, and no status lines inside the chat.
@main struct QuietTranscriptTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL " + label) }
        }
        let agents: Set<String> = ["Eve", "Claude", "Codex"]
        func held(_ text: String, _ state: String = "streaming", _ author: String = "Eve") -> Bool {
            TranscriptFlow.isHeld(author, state: state, agentNames: agents, text: text)
        }

        // A Pass arriving letter by letter never gets a bubble (Codex's regression check)
        for partial in ["", " ", "P", "PA", "PAS", "PASS", "PASS.", "Pass", "pa", "  pass  "] {
            check(held(partial), "streaming \"\(partial)\" is held, so no bubble flashes")
        }
        // A real reply shows as soon as it's clearly more than a Pass
        check(!held("Passing"), "\"Passing\" is a real reply and shows")
        check(!held("PASS: all checks succeeded"), "a test result starting with PASS shows")
        check(!held("Pa…rtly done"), "text that stops matching PASS shows")
        check(!held("Hi"), "an ordinary reply shows from its first words")
        check(!held("P", "completed"), "a finished reply is never held here (quiet chat decides)")
        check(!held("P", "failed"), "a failed reply is never held: problems stay visible")
        check(!held("P", "interrupted"), "a stopped reply is never held")
        check(held("anything", "queued"), "a queued reply is still held")
        check(!held("PA", "streaming", "Jason"), "Jason's own messages are never held")

        // Wiring: hidden lines leave the list; status lives under the chat, not in it
        let app = (try? String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)) ?? ""
        check(!app.isEmpty, "source found for the wiring checks")
        check(app.contains("guard showsInTranscript(message) else { return false }"), "hidden lines are filtered out before the list is built")
        check(app.contains("if message.isPassReceipt { return false }"), "pass receipts stay out of the transcript, including Find")
        check(app.contains("return [\"failed\", \"unconfirmed\"].contains(message.state) ||"), "failure cards bypass the speaking queue")
        check(app.contains("behindTheScenes || !messageSearch.isEmpty || !BehindTheScenes.hides(message)"), "Behind the scenes setting and Find still show them")
        check(!app.contains("ThinkingLine(names: pendingAuthors"), "no \"…is thinking\" line inside the chat")
        check(!app.contains("if message.state == \"streaming\", let seat { AgentStatus("), "no \"Replying · 0:03\" footer inside a bubble")
        check(app.contains("} else if message.state != \"completed\" { Text(label(message.state))"), "no \"Done\" label on finished replies")
        check(app.contains("Label(label(message.state), systemImage: \"exclamationmark.triangle\")"), "failed and unconfirmed replies still say so")
        check(app.contains("RoomReplyingLine(busy:"), "the strip under the chat still says who is replying")
        // Jason, Nov 15: who is replying sits at the bottom of the chat, left of Last read,
        // larger; the area above the composer is tighter and no longer carries it.
        if let overlay = app.range(of: ".overlay(alignment: .bottom) {"), let lastRead = app.range(of: "Last read ↑", range: overlay.upperBound..<app.endIndex), let line = app.range(of: "RoomReplyingLine(busy:", range: overlay.upperBound..<app.endIndex) {
            check(line.lowerBound < lastRead.lowerBound, "the replying line comes first (left), then Last read, in one bottom row")
        } else { check(false, "the bottom-of-chat row holds both the replying line and Last read") }
        if let composerStart = app.range(of: "private var composer: some View {"), let composerEnd = app.range(of: "private var contextDetails: some View {") {
            check(!app[composerStart.upperBound..<composerEnd.lowerBound].contains("RoomReplyingLine("), "the replying line is no longer above the composer")
            check(app[composerStart.upperBound..<composerEnd.lowerBound].contains("VStack(spacing: 5)"), "the chips area above the composer is tighter")
        }
        let pane = (try? String(contentsOfFile: "Sources/Silkwire/RoomPaneControls.swift", encoding: .utf8)) ?? ""
        check(pane.contains("InitialCircle(name: $0, size: Self.avatar, snug: true)") && !pane.contains("WorkingSpider(reduceMotion: reduceMotion).scaleEffect(0.78)"), "Ari is full size, beside the replying teammates' avatars")

        // Silkwire's turn deliveries never flash in (Jason's "Silkwire · Sending" screenshot, Nov 14)
        let round = "Conversation round from Silkwire (not a new message from Jason). Read the latest discussion and respond only with something new. If you have nothing to add to what you have seen, reply with exactly PASS."
        for state in ["queued", "sending", "streaming", "sent", "completed", "interrupted", "cancelled"] {
            let delivery = Message(author: "Silkwire", text: round, state: state, detail: ConversationStore.chimeInDetail)
            check(BehindTheScenes.hides(delivery), "a round delivery is hidden while \(state)")
        }
        for detail in ["Pass continuation", ConversationStore.taskContinuation, BackgroundJobText.followUpDetail] {
            check(BehindTheScenes.hides(Message(author: "Silkwire", text: "x", state: "sending", detail: detail)), "a \(detail) delivery is hidden while sending")
        }
        check(!BehindTheScenes.hides(Message(author: "Silkwire", text: round, state: "failed", detail: ConversationStore.chimeInDetail)), "a delivery that failed stays visible")
        check(!BehindTheScenes.hides(Message(author: "Silkwire", text: round, state: "unconfirmed", detail: ConversationStore.chimeInDetail)), "an unconfirmed delivery stays visible")
        check(!BehindTheScenes.hides(Message(author: "Jason", text: "Try some more", state: "sending")), "Jason's own message on its way always shows")
        let controls = (try? String(contentsOfFile: "Sources/Silkwire/RoomPaneControls.swift", encoding: .utf8)) ?? ""
        check(controls.contains("$0.author != ReplyScroll.userAuthor && !ConversationStore.isPassContinuation($0)"), "no \"Silkwire is replying\" while a delivery is on its way")
        // Landing strip: following parks the newest text above the Last read button
        check(app.contains("Color.clear.frame(height: TranscriptFlow.landingStrip).id(\"bottom\")"), "a fixed landing strip sits under the last bubble")
        check(TranscriptFlow.landingStrip >= 40 && TranscriptFlow.landingStrip <= 52, "the strip holds the bottom row (who is replying, Last read) so it never covers the last bubble (Jason, Nov 15)")
        check(TranscriptFlow.isAtEnd(contentEnd: 900 - TranscriptFlow.landingStrip, viewport: 900), "parked on the strip still counts as at the end, so following continues")

        print(failures == 0 ? "PASS: QuietTranscriptTests \(checks) checks" : "FAIL: \(failures) of \(checks) checks")
        exit(failures == 0 ? 0 : 1)
    }
}
