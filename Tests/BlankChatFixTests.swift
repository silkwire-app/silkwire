import Foundation

// blank-fix-1 (Nov 17). The reproducible blank chat: the transcript was one LazyVStack, which
// lays out only the rows near the view and estimates the height of every other row. In long
// rooms of tall replies those estimates were thousands of points wrong and changed as rows came
// and went (a Send, a reply arriving, a review closing), so the scroll view was left where the
// stack had laid out no row (blank) or a scroll by id aimed at the wrong row (Save landing on the
// next reply). The rows from the normal window on are now laid out in full; only rows older than
// that, drawn while the room is widened, stay lazy, and where the full part starts is kept while
// the room is widened so no drawn row moves between the two. Each drawn message's display text is
// kept while the message is unchanged, so laying out every newest row costs no more than before.
// Pure checks: no window, no provider, no library.
@main struct BlankChatFixTests {
    @MainActor static func main() {
        var checks = 0, failures = 0
        func check(_ value: Bool, _ message: String) {
            checks += 1
            if value { print("PASS: " + message) } else { failures += 1; print("FAIL: " + message) }
        }
        let source = { (name: String) in (try? String(contentsOfFile: "Sources/Silkwire/" + name, encoding: .utf8)) ?? "" }
        let app = source("SilkwireApp.swift"), column = source("RoomColumn.swift"), models = source("Models.swift")
        check(!app.isEmpty && !column.isEmpty && !models.isEmpty, "sources found")

        // The transcript: the stack is laid out in full and every drawn row is its direct child. No
        // row is lazy any more: the drawn rows are bounded wherever Jason reads (TranscriptSpan,
        // windowed-1), so none needs an estimated height.
        let transcript = app.components(separatedBy: "    fileprivate var transcript: some View {").last ?? ""
        check(transcript.contains("            ScrollView {\n                VStack(alignment: .leading, spacing: 10) {\n                    if roomMessages.isEmpty {"), "the transcript's stack is laid out in full (a VStack, not a LazyVStack)")
        check(transcript.contains("let drawn = drawnRows(all, limit: limit)") && transcript.contains("let shown = all[drawn.range]"), "the drawn rows are the span's (TranscriptSpan), not the whole window")
        // day-dividers-1: each row also gets its day (the divider is drawn inside the row's own frame).
        check(transcript.contains("ForEach(order) { message in transcriptRow(message, hit: hit, highlightedQuestion: highlightedQuestion, day: days[message.id]) }"),
              "message rows are children of the fully laid-out stack")
        check(!transcript.contains("LazyVStack("), "no lazy stack is left in the transcript")
        check(transcript.contains("if drawn.spacer > 0 { Color.clear.frame(height: drawn.spacer)") && transcript.contains("if drawn.newer > 0 { TranscriptNewerBelow(count: drawn.newer) }"), "released rows stand in as one block of their height; rows not drawn below are counted")
        let row = app.components(separatedBy: "@ViewBuilder private func transcriptRow(").last?.components(separatedBy: "    fileprivate var transcript: some View {").first ?? ""
        check(row.contains(".frame(maxWidth: .infinity).id(message.id)")
              && row.contains(".background(transcriptFrame(message.id))")
              && row.contains("preference(key: TranscriptFrames.self, value: [id:"),
              "message rows keep a scroll ID and report their frame")
        check(row.contains("var shown = display(message)") && row.contains("TranscriptMessageRow(message: shown,"),
              "every row starts from the cached display text before applying the named pause line")
        // A row holds the room's ID, never the room: a closure that names `conversation` or `store`
        // without a capture list captures the whole column, the room's message list included
        // (blank-cache-2: 981 copies of the list after 1,000 arrivals, held through hover responders).
        let rowCall = row.components(separatedBy: "TranscriptMessageRow(message:").last?.components(separatedBy: ".equatable()").first ?? ""
        check(row.contains("let room = conversation.id, project = conversation.projectID, id = message.id, text = message.text"), "the row's closures are given the room's ID and Project, the message's ID and text")
        let kept = ["destinations: { [", "share: { [", "roomTitle: { [", "stop: { [", "toggleRead: { [", "revealFile: { [", "nil : { [", "save: { [", "discard: { [", "review: { [", "scroll: { [", "reviewTop: { ["]
        check(!rowCall.isEmpty && !rowCall.contains("conversation") && kept.allSatisfy { rowCall.contains($0) }, "every closure a row keeps has a capture list and none names the room (\(kept.count) closures)")
        check(app.contains("var value = ui.displayed(message)"), "display() goes through the room's cache")

        // Replies arriving while Jason reads are drawn below the same first row even in the frame
        // before the arrival handler grows the window.
        do {
            let ui = RoomUI()
            var all = (0..<60).map { Message(author: "Claude", text: "row \($0)", state: "completed") }
            check(ui.drawnLimit(25, all, paused: true) == 25, "the first draw takes the window as it is")
            ui.drew(all[35].id)
            all += (0..<2).map { Message(author: "Claude", text: "arrived \($0)", state: "completed") }
            check(ui.drawnLimit(25, all, paused: true) == 27, "two unhandled arrivals while reading: the same first row stays drawn")
            check(ui.drawnLimit(25, all, paused: false) == 25, "while following the window slides as before")
            check(TranscriptWindow.holding(limit: 25, oldCount: 60, newCount: 62, readingIndex: nil) == 27, "which is the window the arrival handler then sets")
            ui.handledCount = all.count
            check(ui.drawnLimit(25, all, paused: true) == 25, "once handled, the room's own window is used (Find closing can shrink it)")
            all += [Message(author: "Claude", text: "one more", state: "completed")]
            ui.drew(UUID())
            check(ui.drawnLimit(25, all, paused: true) == 25, "an unknown first row changes nothing")
            check(app.contains("let limit = windowLimit(all)") && app.contains("return ui.writingLimit(ui.drawnLimit(displayLimit, all, paused: followPaused), all, paused: followPaused)") && app.contains("let _ = ui.drewWindow(shown)") && column.contains("func drewWindow(_ window: ArraySlice<Message>) { drew(window.first?.id); keepDisplayed(window) }") && app.contains("ui.handledCount = new"), "the transcript draws with it and the arrival handler marks each count handled")
        }

        // blank-cache-1: when replies land fast SwiftUI can skip a count (the handler sees 45 -> 46
        // but never 44 -> 45). The window was set for 44, first row 15. Holding from 45 drops that
        // row (limit 30, first row 16: everything below moves up by its height); holding from the
        // count the window was set for keeps it.
        check(TranscriptWindow.range(count: 46, limit: TranscriptWindow.holding(limit: 29, oldCount: 45, newCount: 46, readingIndex: nil)).lowerBound == 16, "a skipped count, held from the handler's old count, drops the first drawn row (the drift)")
        check(TranscriptWindow.range(count: 46, limit: TranscriptWindow.holding(limit: 29, oldCount: 44, newCount: 46, readingIndex: nil)).lowerBound == 15, "held from the count the window was set for, the first drawn row stays")
        check(app.contains("let handled = ui.handledCount ?? old") && app.components(separatedBy: "TranscriptWindow.holding(limit: shownLimit, oldCount: handled, newCount: new").count == 3 && !app.contains("TranscriptWindow.holding(limit: shownLimit, oldCount: old"), "both paused-arrival holds start from the count the window was set for")

        // blank-cache-2: the same skip swallowed a whole Send batch in the app (the handler saw
        // 71 -> 72, then 77 -> 78), so Send did not resume following or pin the new message. The
        // prompt and Send rules now look at everything since the count last handled.
        do {
            var room = (0..<44).map { Message(author: $0 % 4 == 0 ? ReplyScroll.userAuthor : "Claude", text: "row \($0)", state: $0 % 4 == 0 ? "sent" : "completed") }
            let mine = Message(author: ReplyScroll.userAuthor, text: "A new message", state: "sent")
            room.append(mine); room += ["Claude", "Codex", "Eve"].map { Message(author: $0, text: "", state: "queued") }
            room.append(Message(author: "Claude", text: "a fast arrival", state: "completed"))
            check(!ReplyScroll.sendResumesFollowing(oldCount: 48, messages: room, autoScroll: true) && ReplyScroll.pinAfterAppend(oldCount: 48, messages: room, enabled: true, current: nil) != mine.id,
                  "a Send batch hidden by a skipped count (seen as 48 -> 49) is missed from the handler's old count")
            check(ReplyScroll.sendResumesFollowing(oldCount: 44, messages: room, autoScroll: true) && ReplyScroll.pinAfterAppend(oldCount: 44, messages: room, enabled: true, current: nil) == mine.id,
                  "from the count last handled (44) the Send resumes following and pins the new message")
            check(app.contains("pinnedPrompt = ReplyScroll.pinAfterAppend(oldCount: handled,") && app.contains("let sent = ReplyScroll.sendResumesFollowing(oldCount: handled,")
                  && !app.contains("pinAfterAppend(oldCount: old") && !app.contains("sendResumesFollowing(oldCount: old"), "the prompt and Send rules start from the count last handled")
        }

        // The windows themselves are unchanged.
        check(RoomDisplayWindow.normal == 25 && TranscriptWindow.initial == 25, "the normal window is still the newest 25 messages")

        // The display cache gives exactly what Message.forDisplay gives, and follows every change.
        let ui = RoomUI()
        let local = names["claude"] ?? "Claude"
        var reply = Message(author: local, text: "First words of a reply.", state: "streaming")
        check(reply.displayHidesMarkers, "a local teammate's reply is parsed for display")
        check(ui.displayed(reply) == reply.forDisplay, "a reply shows as forDisplay shows it")
        let first = ui.displayed(reply)
        check(ui.displayed(reply) == first, "unchanged, the same display comes back")
        reply.text += " More words streamed in."
        check(ui.displayed(reply).text == reply.forDisplay.text && ui.displayed(reply).text.hasSuffix("More words streamed in."), "a streamed change is shown at once")
        reply.state = "completed"
        check(ui.displayed(reply) == reply.forDisplay && ui.displayed(reply).state == "completed", "a state change is shown at once")
        let mine = Message(author: ReplyScroll.userAuthor, text: "Jason's words stay exactly as written.", state: "sent")
        check(!mine.displayHidesMarkers && ui.displayed(mine) == mine, "Jason's own message is shown as written (never parsed)")
        let remote = Message(author: "Somebody Remote", text: "Words that look like markers stay words.", state: "completed")
        check(ui.displayed(remote) == remote.forDisplay && ui.displayed(remote) == remote, "a non-local author is shown as written, as forDisplay does")
        // Many messages: still right, bounded by what is drawn and by a hard limit (blank-cache-1:
        // the old 400-entry cache emptied itself and re-parsed every row of a bigger room on every
        // redraw; TranscriptCacheScaleTests measures that).
        for index in 0..<900 { _ = ui.displayed(Message(author: local, text: "Synthetic reply \(index).", state: "completed")) }
        check(ui.displayed(reply) == reply.forDisplay, "after many messages the cache is still right")
        check(!column.contains("shown.removeAll(keepingCapacity: true)") && column.contains("if shownBytes + bytes <= Self.displayCacheLimit {"), "the cache never empties itself; past its hard limit it just stops keeping more")
        check(app.contains("let _ = ui.drewWindow(shown)") && column.contains("keepDisplayed(window) }"), "the transcript trims the cache to its drawn window on every redraw")
        check(column.contains("shown = [:]; shownBytes = 0; keptWindow = nil"), "a room that leaves the screen lets its cache go")

        // Cheap: an unchanged row costs a comparison, not a parse.
        let long = Message(author: local, text: (0..<400).map { "Paragraph \($0) of a long synthetic reply, with enough words to make parsing it measurable." }.joined(separator: "\n\n"), state: "completed")
        _ = ui.displayed(long)
        let clock = ContinuousClock(), passes = 2_000
        let cached = clock.measure { for _ in 0..<passes { _ = ui.displayed(long) } }
        let parsed = clock.measure { for _ in 0..<passes { _ = long.forDisplay } }
        func micro(_ d: Duration) -> Double { (Double(d.components.seconds) * 1e6 + Double(d.components.attoseconds) / 1e12) / Double(passes) }
        print(String(format: "  long reply (%d characters): parse %.1f µs, cached %.1f µs", long.text.count, micro(parsed), micro(cached)))
        check(micro(cached) * 5 < micro(parsed), "a cached row is at least 5 times cheaper than parsing it again")

        print("BlankChatFixTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
