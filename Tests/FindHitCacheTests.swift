import Foundation

// windowed-1: Find's matches are kept per message while its text is unchanged (RoomUI.searchHits),
// so a reply streaming into a long room with Find open no longer searches all of the room's text on
// every read. The kept matches must be exactly SearchHit.find's, in the same order.
@main struct FindHitCacheTests {
    static func main() {
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; if ok { print("PASS " + label) } else { failures += 1; print("FAIL " + label) } }
        func same(_ a: [SearchHit], _ b: [SearchHit]) -> Bool { a.map(\.id) == b.map(\.id) && a.map(\.anchor) == b.map(\.anchor) }
        let words = "build memory room teammate sidebar composer reply scroll staging library page note".split(separator: " ").map(String.init)
        var messages = (0..<4000).map { i in
            Message(author: i % 4 == 0 ? ReplyScroll.userAuthor : "Claude", text: (0..<(20 + i % 300)).map { words[($0 * 7 + i) % words.count] }.joined(separator: i % 9 == 0 ? "\n" : " ") + (i == 2000 ? "\nMidpointofthebigroom here." : ""), state: "completed")
        }
        let ui = RoomUI()
        check(same(ui.searchHits(messages, query: "Midpointofthebigroom"), SearchHit.find(in: messages, query: "Midpointofthebigroom")), "the first search matches SearchHit.find")
        let first = ui.hitSearches
        check(first == messages.count, "the first search reads every message once")
        _ = ui.searchHits(messages, query: "Midpointofthebigroom")
        check(ui.hitSearches == first, "an unchanged room is not searched again")

        // A reply streams in, word by word, at the end.
        messages.append(Message(author: "Codex", text: "", state: "streaming"))
        for w in 0..<50 {
            messages[messages.count - 1].text += (w == 25 ? " midpointofthebigroom" : " word")
            let kept = ui.searchHits(messages, query: "Midpointofthebigroom")
            if w == 0 || w == 25 || w == 49 { check(same(kept, SearchHit.find(in: messages, query: "Midpointofthebigroom")), "streaming word \(w + 1): the same matches as a full search (case-insensitive match included)") }
        }
        check(ui.hitSearches == first + 50, "each streamed word searches only the reply being written (\(ui.hitSearches - first) searches for 50 words)")

        // A new query, an edited message, a removed message.
        check(same(ui.searchHits(messages, query: "sidebar"), SearchHit.find(in: messages, query: "sidebar")), "a new query: the same matches")
        messages[10].text = "sidebar sidebar"
        messages.remove(at: 30)
        check(same(ui.searchHits(messages, query: "sidebar"), SearchHit.find(in: messages, query: "sidebar")), "after an edit and a removal: the same matches, in the same order")
        check(ui.searchHits(messages, query: "").isEmpty, "no query: no matches")

        // What it saves: ten reads while one reply streams, against ten full searches.
        let t0 = Date(); for i in 0..<10 { messages[messages.count - 1].text += " w\(i)"; _ = SearchHit.find(in: messages, query: "Midpointofthebigroom") }
        let full = Date().timeIntervalSince(t0) * 1000
        _ = ui.searchHits(messages, query: "Midpointofthebigroom")
        let t1 = Date(); for i in 0..<10 { messages[messages.count - 1].text += " v\(i)"; _ = ui.searchHits(messages, query: "Midpointofthebigroom") }
        let kept = Date().timeIntervalSince(t1) * 1000
        print(String(format: "METRICS 4,000 messages, 10 reads while a reply streams: full search %.1f ms, kept matches %.1f ms", full, kept))
        check(kept * 10 < full, "kept matches cost under a tenth of searching the whole room")

        print("\(checks - failures) of \(checks) checks passed")
        if failures > 0 { exit(1) }
    }
}
