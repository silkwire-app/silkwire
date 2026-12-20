import Foundation

// blank-cache-1 (Nov 17). The display cache that blank-fix-1 added (RoomUI.displayed) held at
// most 400 messages and emptied itself when full. The transcript lays out every row of its full
// part on every redraw, and while Jason reads (following paused) that part keeps every reply that
// arrives, so a room drawing more than 400 rows re-parsed every one of them on every redraw: a
// cliff from well under a millisecond to hundreds of milliseconds per redraw (Codex: 399 rows
// 0.7 ms, 401 rows 556 ms). This suite sweeps the production RoomUI the way the transcript does:
// the same unchanged long replies, in the same order, again and again, at 399, 400, 401 and
// 1,000+ rows, and counts how many rows were parsed again in each repeated sweep.
//
// How a re-parse is seen without any hook in the app: Message.forDisplay builds a new string, so a
// parsed row's display text is new storage, while a cached row comes back as the very same value.
// The previous sweep's results are kept alive, so no new string can reuse their memory.
// Pure checks: no window, no provider, no library.
@main struct TranscriptCacheScaleTests {
    @MainActor static func main() {
        var checks = 0, failures = 0
        func check(_ value: Bool, _ message: String) {
            checks += 1
            if value { print("PASS: " + message) } else { failures += 1; print("FAIL: " + message) }
        }
        func storage(_ text: String) -> UInt {
            var copy = text
            return copy.withUTF8 { UInt(bitPattern: $0.baseAddress) }
        }
        let local = names["claude"] ?? "Claude"
        // A long reply: about 13 KB of ordinary markdown, as a long teammate answer is, ending with a
        // team-memory marker the transcript hides, so its display text differs from its text (the
        // costly case: the cache must keep a second copy).
        func reply(_ index: Int, marker: Bool = true) -> Message {
            let paragraphs = (0..<130).map { "Paragraph \($0) of synthetic reply \(index): what was checked, what passed, and what still needs a look by eye." }
            let note = marker ? "\n\n<<REMEMBER {\"kind\":\"done\",\"text\":\"Synthetic note \(index).\"}>>" : ""
            return Message(author: local, text: paragraphs.joined(separator: "\n\n") + note, state: "completed")
        }
        let sample = reply(0)
        check(sample.displayHidesMarkers, "a local teammate's long reply is parsed for display")
        check(sample.forDisplay.text != sample.text && !sample.forDisplay.text.contains("<<REMEMBER"), "its marker is hidden on display, so its display text differs")
        check(storage(sample.forDisplay.text) != storage(sample.forDisplay.text) && storage(sample.forDisplay.text) != storage(sample.text),
              "calibration: every parse makes new storage, so a re-parse is visible")

        let clock = ContinuousClock()
        func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1e3 + Double(d.components.attoseconds) / 1e15 }
        let parse = clock.measure { for _ in 0..<50 { _ = sample.forDisplay } }
        let parseMS = ms(parse) / 50
        print(String(format: "  one long reply (%d characters): parse %.3f ms", sample.text.utf8.count, parseMS))

        struct Row { let rows: Int; let sweepMS: Double; let reparsed: Int; let wrong: Int }
        var table: [Row] = []
        for count in [399, 400, 401, 1_000, 1_500] {
            let ui = RoomUI()
            let messages = (0..<count).map { reply($0) }
            var previous = messages.map { ui.displayed($0) }   // the first sweep fills the cache
            var times: [Double] = [], reparsed = 0, wrong = 0
            for _ in 0..<5 {
                var current: [Message] = []; current.reserveCapacity(count)
                let d = clock.measure { for message in messages { current.append(ui.displayed(message)) } }
                times.append(ms(d))
                for (a, b) in zip(previous, current) {
                    if storage(a.text) != storage(b.text) { reparsed += 1 }
                    if a != b { wrong += 1 }
                }
                previous = current
            }
            let median = times.sorted()[times.count / 2]
            table.append(Row(rows: count, sweepMS: median, reparsed: reparsed, wrong: wrong))
            print(String(format: "  %5d unchanged rows: repeated sweep %.2f ms (median of 5), rows parsed again %d of %d", count, median, reparsed, count * 5))
        }
        for row in table {
            check(row.wrong == 0, "\(row.rows) rows: every repeated sweep shows exactly what forDisplay shows")
            check(row.reparsed == 0, "\(row.rows) rows: no unchanged row is parsed again on a repeated sweep (\(row.reparsed) were)")
            // No cliff: a repeated sweep costs far less than parsing its rows (a tenth at most).
            check(row.sweepMS < Double(row.rows) * parseMS / 10, String(format: "%d rows: a repeated sweep (%.2f ms) costs under a tenth of parsing them (%.1f ms)", row.rows, row.sweepMS, Double(row.rows) * parseMS))
        }

        // Why evicting the oldest entry is not enough: a model of a 400-entry cache that drops its
        // oldest entry, swept over 401 rows in the same order every time, misses on every row.
        do {
            var order: [Int] = [], held = Set<Int>(), misses = 0
            for sweep in 0..<6 {
                for row in 0..<401 where !held.contains(row) {
                    if sweep > 0 { misses += 1 }
                    if order.count == 400 { held.remove(order.removeFirst()) }
                    order.append(row); held.insert(row)
                }
            }
            print("  model, oldest-first eviction, 400 entries, 401 rows: \(misses) misses of \(401 * 5) on repeated sweeps")
            check(misses == 401 * 5, "model: oldest-first eviction at 400 entries would still re-parse every row of a 401-row sweep")
        }

        // The cache's own counts agree, and a streamed change is shown at once (only that row is parsed again).
        let mem = { () -> Int in Int(mstats().bytes_used) }
        do {
            let ui = RoomUI()
            var messages = (0..<1_500).map { reply($0) }
            for message in messages { _ = ui.displayed(message) }
            ui.keepDisplayed(messages)
            let filled = ui.displayCacheReport
            check(filled["entries"] == 1_500 && filled["parses"] == 1_500, "1,500 rows drawn: all 1,500 kept after one parse each (\(filled))")
            for _ in 0..<3 { ui.keepDisplayed(messages); for message in messages { _ = ui.displayed(message) } }
            let swept = ui.displayCacheReport
            check(swept["parses"] == 1_500 && swept["hits"] == 4_500, "three more sweeps of 1,500 unchanged rows: 4,500 served from the cache, no parse (\(swept))")
            let streaming = messages.count - 1
            messages[streaming].state = "streaming"
            for word in 0..<20 {
                messages[streaming].text += " streamed\(word)"
                ui.keepDisplayed(messages)
                var last = Message(author: "", text: "", state: "")
                for message in messages { last = ui.displayed(message) }
                if word == 19 { check(last.text == messages[streaming].forDisplay.text && last.text.hasSuffix("streamed19"), "every streamed word is shown at once") }
            }
            let streamed = ui.displayCacheReport
            check(streamed["parses"] == 1_520 && streamed["entries"] == 1_500, "20 streamed words into one row of 1,500: 20 parses, all of them that row (\(streamed))")
            messages[streaming].state = "completed"
            check(ui.displayed(messages[streaming]).state == "completed", "the finished state is shown at once")

            // Released when no longer drawn: Latest returns the room to its newest 25.
            let bytesKept = streamed["bytes"] ?? 0, before = mem()
            ui.keepDisplayed(Array(messages.suffix(25)))
            let after = ui.displayCacheReport, freed = before - mem()
            print(String(format: "  window back to the newest 25: entries %d -> %d, kept text %.1f MB -> %.2f MB, live heap down %.1f MB", 1_500, after["entries"] ?? -1, Double(bytesKept) / 1e6, Double(after["bytes"] ?? 0) / 1e6, Double(freed) / 1e6))
            check(after["entries"] == 25 && (after["bytes"] ?? .max) < bytesKept / 50, "back to the newest 25: only their 25 entries are kept")
            check(Double(freed) > Double(bytesKept) * 0.8, String(format: "the let-go display text is really freed (live heap down %.1f MB of %.1f MB kept)", Double(freed) / 1e6, Double(bytesKept) / 1e6))
            for message in messages.suffix(25) { _ = ui.displayed(message) }
            check(ui.displayCacheReport["parses"] == (after["parses"] ?? 0), "the newest 25 still come from the cache after the trim")
            ui.retire()
            check(ui.displayCacheReport["entries"] == 0 && ui.displayCacheReport["bytes"] == 0, "a room that left the screen keeps nothing")
        }

        // A reply with nothing to hide keeps no second copy: only the entry's overhead is counted,
        // and the row is shown exactly as written.
        do {
            let ui = RoomUI()
            let plain = (0..<1_000).map { reply($0, marker: false) }
            check(plain[0].forDisplay == plain[0], "a reply without markers displays as itself")
            for message in plain { _ = ui.displayed(message) }
            check(ui.displayed(plain[0]) == plain[0], "a plain reply is shown as written")
            let report = ui.displayCacheReport
            print("  1,000 long replies without markers: \(report)")
            check(report["entries"] == 1_000 && report["bytes"] == 1_000 * RoomUI.displayEntryOverhead, "1,000 long replies without markers: kept as 1,000 entries of overhead only, no copy of their text")
            for message in plain { _ = ui.displayed(message) }
            check(ui.displayCacheReport["parses"] == 1_000, "and they are served from the cache, not parsed again")
        }

        // The hard limit: past it, further rows are parsed but not kept, and the kept rows keep hitting.
        do {
            let ui = RoomUI()
            let perRow = reply(0).forDisplay.text.utf8.count + RoomUI.displayEntryOverhead
            let count = RoomUI.displayCacheLimit / perRow + 300
            let messages = (0..<count).map { reply($0) }
            for message in messages { _ = ui.displayed(message) }
            let filled = ui.displayCacheReport, kept = filled["entries"] ?? 0
            // The rows are kept in the order they were first drawn, up to the limit.
            let sizes = messages.map { $0.forDisplay.text.utf8.count + RoomUI.displayEntryOverhead }
            var expectKept = 0, total = 0
            for size in sizes where total + size <= RoomUI.displayCacheLimit { total += size; expectKept += 1 }
            check((filled["bytes"] ?? .max) <= RoomUI.displayCacheLimit && kept == expectKept && kept < count, "\(count) long rows: the cache stops at its limit (\(kept) kept, \(filled["bytes"] ?? -1) bytes of \(RoomUI.displayCacheLimit))")
            var times: [Double] = []
            for _ in 0..<3 { times.append(ms(clock.measure { for message in messages { _ = ui.displayed(message) } })) }
            let swept = ui.displayCacheReport, again = (swept["parses"] ?? 0) - (filled["parses"] ?? 0)
            print(String(format: "  %d rows, %d past the limit: repeated sweep %.0f ms, rows parsed again %d (%d per sweep)", count, count - kept, times.sorted()[1], again, again / 3))
            check(again == (count - kept) * 3, "past the limit only the rows that did not fit are parsed again (\(count - kept) a sweep, not \(count))")
            check(times.sorted()[1] < Double(count) * parseMS / 4, "past the limit a sweep costs its extra rows, not all of them")
        }
        print("TranscriptCacheScaleTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
