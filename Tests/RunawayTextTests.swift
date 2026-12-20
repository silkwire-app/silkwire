import Foundation

// Beta 17: the limits for repeated text, on text alone. The rooms that use them are in
// QuietMachineryTests. Set SILKWIRE_RUNAWAY_CORPUS to folders (":" between them) to also read every
// document in them and list what would be collapsed.

@main struct RunawayTextTests {
    static func main() {
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) } }
        func runs(_ text: String) -> [RunawayText.Run] { RunawayText.runs(in: text) }
        func shown(_ text: String) -> String { RunawayText.collapsed(text, runs: runs(text), with: "…") }
        func times(_ unit: String, _ count: Int) -> String { String(repeating: unit, count: count) }

        // Exactly at each limit, and one before it.
        for (name, unit, limit) in [("dots", ".", 240), ("question marks", "?", 240), ("emoji", "😂", 240), ("dashes", "-", 1000), ("box lines", "─", 1000), ("spaces", " ", 1000), ("empty lines", "\n", 1000), ("a letter", "a", 1000), ("zeros", "0", 1000)] {
            check(runs("Words " + "x" + times(unit, limit - 1)).isEmpty || unit == "a" && runs("Words x" + times(unit, limit - 1)).isEmpty, "\(name): \(limit - 1) stay")
            let found = runs("Words x" + times(unit, limit + 1))
            check(found.count == 1 && abs((found.first?.count ?? 0) - limit) <= 2, "\(name): past \(limit) is one run (\(found.map(\.count)))")
        }
        check(runs(times("...\n", 59)).isEmpty && runs(times("...\n", 61)).count == 1, "the same short line of dots: 60 times")
        check(runs(times(".,;? ", 60)).count == 1 && runs(times(".,;? ", 40)).isEmpty, "mixed marks count together, spaces included")
        check(runs(times("the ", 300)).count == 1 && runs(times("the ", 200)).isEmpty, "one short word, over and over")
        check(runs(times("哈", 900)).isEmpty && shown(times("哈", 1200)) == "…", "letters of more than one byte are counted as characters")
        check(runs(times("- yes\n- no\n", 150)).isEmpty && runs(times("yes\n", 1500)).count == 1, "a list of the same short lines, up to 4,000 characters")
        check(runs(times("👩‍💻", 300)).count == 1 && shown("Hi " + times("👩‍💻", 300)) == "Hi …", "joined emoji stay whole")

        // What is around a run is untouched.
        check(shown("Before" + times(".", 500) + " after.\n\nNext.") == "Before… after.\n\nNext.", "the words on both sides stay")
        check(shown("A" + times(".", 400) + "\n\nMiddle words.\n\nB" + times("!", 400)) == "A…\n\nMiddle words.\n\nB…", "two runs, each on its own")
        check(shown(shown("A" + times(".", 400))) == "A…", "collapsing twice changes nothing")
        check(runs("A" + times(".", 400)).first?.note == "Repeated text left out: 400 characters of “......”.", "the line in Details")

        // Code, tables, dividers, drawings.
        check(runs("```\n" + times(".", 5000) + "\n```").isEmpty && runs("~~~\n" + times("ha ", 2000)).isEmpty, "fenced code, closed or still open")
        check(runs("```\ncode\n```\n" + times(".", 500)).count == 1, "after the code has closed, text is text again")
        check(runs("`" + times(".", 800) + "`").isEmpty && runs("Use `x` " + times(".", 400)).count == 1, "inline code, and the words after it")
        check(runs(times("| 0 | 0 |\n", 400)).isEmpty && runs("a | b\n--- | ---\n" + times("... | ...\n", 200)).isEmpty, "tables, with and without outer bars")
        check(runs(times("-", 400) + "\n" + times("=", 400) + "\n" + times("─", 400)).isEmpty, "dividers much longer than the longest real one")
        check(runs((1...40).map { times(".", $0) }.joined(separator: "\n")).isEmpty, "a triangle of dots")
        check(runs((1...60).map { times(" ", 60 - $0) + times("* ", $0) }.joined(separator: "\n")).isEmpty, "a tall triangle of stars")
        check(runs(times("#          #\n", 80)).isEmpty && runs(times("  |\n", 80)).isEmpty, "walls and stems of a drawing")
        check(runs((0..<30).map { _ in times("⠿⣿⡇ ", 12) }.joined(separator: "\n")).isEmpty, "braille pictures")
        check(runs("well" + times(".", 12) + " " + times("wait... ", 100)).isEmpty, "ordinary dots")
        check(runs(times("0, ", 300)).isEmpty && runs(times("ab12 ", 100) + "end").isEmpty, "short lists of numbers")
        check(runs("").isEmpty && runs("Plain words.").isEmpty, "plain words")

        // Looking while it streams costs little, however long the reply.
        do {
            var watch = RunawayWatch(), text = "", looks = 0
            let word = "words that go on, and on; ", start = Date()
            for _ in 0..<16_000 { text += word; if watch.sees(text) { looks += 1 } }
            let took = Date().timeIntervalSince(start)
            check(looks == 0 && took < 4, "a 400,000-character reply in 16,000 pieces: \(String(format: "%.2f", took)) s of looking in all")
            var caught = 0
            for n in 1...8000 { text += "."; if watch.sees(text) { caught = n; break } }
            check(caught >= 240 && caught < 8000, "then dots are caught after \(caught)")
            var short = RunawayWatch(), reply = "A short reply", at = 0
            for n in 1...2000 { reply += "."; if short.sees(reply) { at = n; break } }
            check(at >= 240 && at <= 310, "in a short reply, after \(at) dots")
        }
        if let folders = ProcessInfo.processInfo.environment["SILKWIRE_RUNAWAY_CORPUS"] {
            var files = 0, bytes = 0, hits = 0
            for folder in folders.split(separator: ":") {
                guard let walk = FileManager.default.enumerator(atPath: String(folder)) else { continue }
                for case let path as String in walk where ["md", "txt", "swift", "html", "csv"].contains((path as NSString).pathExtension) && !path.contains("/logs/") && !path.contains(".git/") {
                    guard let data = FileManager.default.contents(atPath: folder + "/" + path), data.count < 3_000_000, let text = String(data: data, encoding: .utf8) else { continue }
                    files += 1; bytes += data.count
                    // Source files are code whatever is around them; documents are read as a reply would be.
                    for run in runs(text) { hits += 1; print("CORPUS \(path.suffix(90)): \(run.note)") }
                }
            }
            print("CORPUS: \(files) files, \(bytes / 1_000_000) MB, \(hits) runs")
        }
        print("RunawayTextTests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
