import Foundation

/// Text that keeps repeating itself: one character, or the same few, far past any real use
/// ("......" for a whole screen). It is stopped while it streams (NativeRoom), collapsed on screen and
/// left out of the history teammates read (ReplyTidy). The saved message keeps every character.
///
/// The limits come from real text: 60,678 files of this project's documents, receipts, sources and logs
/// (handoffs/cc2/quiet-machinery, measurements/). Outside code, the longest real runs there are:
///   dots, commas, question marks and other sentence marks: 7
///   one letter or digit: 42
///   a divider ("────"): 118
///   spaces that line up columns: 497
/// So sentence marks stop at 240, about three full lines of nothing else, and everything that has a
/// long real use stops at 1,000. When it isn't clear, the text stays.
///
/// Never touched: fenced and inline code, tables, dividers, ASCII art, ordinary "...".
enum RunawayText {
    /// Sentence marks, symbols and emoji in one unbroken line.
    static let markLimit = 240
    /// Dividers, line drawing, spaces, letters and digits.
    static let longLimit = 1000
    /// The same short line of marks, over and over ("...", next line "...").
    static let lineLimit = 60
    static let drawnLineLimit = 250
    static let shortLine = 12
    /// Lines of marks whose shapes differ, or the same few short lines with words: they may be a drawing
    /// or a list, so this is far past either.
    static let blockLimit = 4000
    /// The longest unit that counts as "the same few characters", in bytes ("ha ha ", "definitions? ").
    static let unitLimit = 16

    struct Run: Equatable {
        let range: Range<String.Index>
        let count: Int
        /// The first few characters of it, for the Details line.
        let sample: String
        var isBlank: Bool { sample.allSatisfy(\.isWhitespace) }
        var note: String {
            let number = count.formatted(.number.locale(Locale(identifier: "en_US")))
            return isBlank ? "Repeated text left out: \(number) blank characters." : "Repeated text left out: \(number) characters of “\(sample)”."
        }
    }

    // MARK: Looking

    /// Cheap enough for every redraw and every word that arrives: almost every reply ends here.
    static func mightRun(_ text: String) -> Bool {
        guard text.utf8.count >= lineLimit * 2 else { return false }
        var text = text
        return text.withUTF8 { bytes in
            var run = 0, longest = 0
            for byte in bytes {
                if (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) { run = 0 } else { run += 1; if run > longest { longest = run } }
            }
            return longest >= lineLimit * 2 - 1 || !repeats(bytes).isEmpty
        }
    }

    static func runs(in text: String) -> [Run] {
        guard mightRun(text) else { return [] }
        let lines = split(text)
        var found = marks(in: text, lines) + blocks(in: text, lines) + blanks(in: text, lines) + units(in: text, lines)
        found.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = []
        for range in found {
            if let last = merged.last, range.lowerBound <= last.upperBound { merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound) }
            else { merged.append(range) }
        }
        return merged.map { range in
            let words = text[range]
            return Run(range: range, count: words.count, sample: String(words.prefix(6)).replacingOccurrences(of: "\n", with: " "))
        }
    }

    /// `text` with each run replaced: "…" on screen, nothing in history.
    static func collapsed(_ text: String, runs: [Run], with mark: String) -> String {
        var result = "", from = text.startIndex
        for run in runs {
            result += text[from..<run.range.lowerBound] + mark
            from = run.range.upperBound
        }
        return result + text[from...]
    }

    // MARK: Lines

    private struct Line {
        let range: Range<String.Index>
        /// Code or a table row: never looked at.
        var kept: Bool
        /// Only marks and spaces, with at least one mark.
        var marksOnly: Bool
        var blank: Bool
    }
    private static func split(_ text: String) -> [Line] {
        var lines: [Line] = [], fence: String?, start = text.startIndex
        while true {
            let end = text[start...].firstIndex(of: "\n") ?? text.endIndex
            let line = text[start..<end], trimmed = line.drop { $0 == " " || $0 == "\t" }
            var kept = fence != nil
            if let open = fence {
                if trimmed.hasPrefix(open) { fence = nil }
            } else if let open = ["```", "~~~"].first(where: { trimmed.hasPrefix($0) }) {
                // A line of nothing but these characters past any fence is a run or a divider, not code.
                if trimmed.prefix(while: { $0 == open.first }).count < 20 { fence = open; kept = true }
            }
            var mark = false, word = false
            for character in trimmed where !isBlank(character) { if isMark(character) { mark = true } else { word = true; break } }
            lines.append(Line(range: start..<end, kept: kept, marksOnly: mark && !word, blank: !mark && !word))
            guard end < text.endIndex else { break }
            start = text.index(after: end)
        }
        // A table row: cells, a leading bar, or a bar beside a neighbour with one.
        let bars = lines.map { !$0.kept && text[$0.range].contains("|") }
        for i in lines.indices where bars[i] {
            let row = text[lines[i].range]
            if !lines[i].marksOnly || row.drop(while: isBlank).first == "|" || (i > 0 && bars[i - 1]) || (i + 1 < bars.count && bars[i + 1]) { lines[i].kept = true }
        }
        return lines
    }
    static func isBlank(_ character: Character) -> Bool {
        character.isWhitespace || character.unicodeScalars.allSatisfy { [0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF].contains($0.value) }
    }
    static func isMark(_ character: Character) -> Bool { !character.isLetter && !character.isNumber && !isBlank(character) }
    /// Dividers and line drawing, including braille, blocks and box corners.
    static func draws(_ character: Character) -> Bool {
        if "-_=*~#+/\\|<>^()[]{}—–─═·•".contains(character) { return true }
        guard let value = character.unicodeScalars.first?.value else { return false }
        return (0x2500...0x25FF).contains(value) || (0x2800...0x28FF).contains(value) || (0x1FB00...0x1FBFF).contains(value)
    }
    /// Marks that could be a divider, a drawing or Morse code get the long limit.
    private static func couldBeDrawn(_ marks: Substring) -> Bool {
        var drawn = 0, all = 0, morse = true
        for mark in marks where !isBlank(mark) { all += 1; if draws(mark) { drawn += 1 }; if !".-/".contains(mark) { morse = false } }
        return all == 0 || drawn * 10 >= all * 4 || (morse && drawn > 0)
    }

    // MARK: The four shapes

    /// One line: an unbroken stretch of the same few marks, spaces between them included.
    private static func marks(in text: String, _ lines: [Line]) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = []
        for line in lines where !line.kept && !line.blank {
            let words = text[line.range]
            guard words.utf8.count >= markLimit else { continue }
            let indented = words.hasPrefix("    ") || words.hasPrefix("\t")
            var index = words.startIndex, ticks = 0
            while index < words.endIndex {
                guard isMark(words[index]), words[index] != "`" else {
                    // Inline code is stepped over whole; an unclosed one may still be closing.
                    if words[index] == "`" {
                        let next = words.index(after: index)
                        if let close = words[next...].firstIndex(of: "`") { index = words.index(after: close); continue }
                        ticks += 1
                    }
                    index = words.index(after: index); continue
                }
                var end = index, last = index, kinds: Set<Character> = []
                while end < words.endIndex, words[end] != "`", isMark(words[end]) || isBlank(words[end]) {
                    if isMark(words[end]) { kinds.insert(words[end]); last = words.index(after: end) }
                    end = words.index(after: end)
                }
                let stretch = words[index..<last]
                let limit = indented || ticks > 0 || couldBeDrawn(stretch) ? longLimit : markLimit
                if kinds.count <= 8, stretch.count >= limit { found.append(index..<last) }
                index = max(end, words.index(after: index))
            }
        }
        return found
    }
    /// Many lines of nothing but marks.
    private static func blocks(in text: String, _ lines: [Line]) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = [], i = 0
        while i < lines.count {
            guard lines[i].marksOnly, !lines[i].kept else { i += 1; continue }
            var j = i, last = i, count = 0, size = 0, shapes: Set<Substring> = [], kinds: Set<Character> = [], short = true
            while j < lines.count, !lines[j].kept, lines[j].marksOnly || lines[j].blank {
                if lines[j].marksOnly {
                    let words = text[lines[j].range]
                    var shape = words; while let end = shape.last, isBlank(end) { shape.removeLast() }
                    count += 1; size += shape.count; last = j
                    if shapes.count <= 3 { shapes.insert(shape) }
                    if kinds.count <= 8 { kinds.formUnion(shape.filter(isMark)) }
                    // Indented or spaced-out lines are drawn, not repeated.
                    if shape.count > shortLine || shape.first.map(isBlank) == true || shape.contains("  ") { short = false }
                }
                j += 1
            }
            let stretch = text[lines[i].range.lowerBound..<lines[last].range.upperBound], drawn = couldBeDrawn(stretch)
            if kinds.count <= 8, (short && shapes.count <= 3 && count >= (drawn ? drawnLineLimit : lineLimit)) || (!drawn && count > 1 && size >= blockLimit) {
                found.append(lines[i].range.lowerBound..<lines[last].range.upperBound)
            }
            i = max(j, i + 1)
        }
        return found
    }
    /// Spaces and empty lines.
    private static func blanks(in text: String, _ lines: [Line]) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = []
        var start: String.Index?, count = 0
        func close(_ end: String.Index) { if let from = start, count >= longLimit { found.append(from..<end) }; start = nil; count = 0 }
        for line in lines {
            if line.kept { close(line.range.lowerBound); continue }
            var index = line.range.lowerBound
            while index < line.range.upperBound {
                if isBlank(text[index]) { if start == nil { start = index }; count += 1 } else { close(index) }
                index = text.index(after: index)
            }
            if line.range.upperBound < text.endIndex { if start == nil { start = line.range.upperBound }; count += 1 }
        }
        close(text.endIndex)
        return found
    }
    /// The same few characters over and over, letters included ("ha ha ha", "aaaa").
    private static func units(in text: String, _ lines: [Line]) -> [Range<String.Index>] {
        var copy = text
        let spans = copy.withUTF8 { repeats($0) }
        guard !spans.isEmpty else { return [] }
        let kept = lines.filter(\.kept).map(\.range)
        return spans.compactMap { span in
            // Whole characters only, and never across code or a table.
            var low = text.utf8.index(text.startIndex, offsetBy: span.lowerBound), high = text.utf8.index(text.startIndex, offsetBy: span.upperBound)
            while low < high, low.samePosition(in: text) == nil { low = text.utf8.index(after: low) }
            while high > low, high.samePosition(in: text) == nil { high = text.utf8.index(before: high) }
            guard low < high, !kept.contains(where: { $0.overlaps(low..<high) }) else { return nil }
            // The same few lines again and again may be a list or the side of a drawing.
            guard text[low..<high].count >= (text[low..<high].contains("\n") && !text[low..<high].allSatisfy(isBlank) ? blockLimit : longLimit) else { return nil }
            let line = lines.first { $0.range.contains(low) }?.range.lowerBound ?? text.startIndex
            // Inside inline code that was opened on this line.
            guard text[line..<low].filter({ $0 == "`" }).count % 2 == 0, !text[low..<high].contains("`") else { return nil }
            return low..<high
        }
    }
    /// Byte spans of at least `longLimit` (characters are counted by the caller) that repeat a unit of at most `unitLimit` bytes. Every such span
    /// crosses a multiple of half the limit with half of it still ahead, so only those places are tried.
    private static func repeats(_ bytes: UnsafeBufferPointer<UInt8>) -> [Range<Int>] {
        guard bytes.count >= longLimit, let base = bytes.baseAddress else { return [] }
        var found: [Range<Int>] = [], from = 0
        for at in stride(from: 0, to: bytes.count, by: longLimit / 2) where at >= from {
            for unit in 1...unitLimit where at + unit + 64 <= bytes.count && memcmp(base + at, base + at + unit, 64) == 0 {
                var low = at, high = at + unit + 64
                while low > 0, bytes[low - 1] == bytes[low - 1 + unit] { low -= 1 }
                while high < bytes.count, bytes[high] == bytes[high - unit] { high += 1 }
                if high - low >= longLimit { found.append(low..<high); from = high }
                break
            }
        }
        return found
    }
}

/// Looks for a run while a reply streams, without reading the whole reply again for every word.
struct RunawayWatch {
    private var checked = 0
    mutating func sees(_ text: String) -> Bool {
        let size = text.utf8.count
        if size < checked { checked = 0 }
        guard size - checked >= max(64, size / 64) else { return false }
        checked = size
        return !RunawayText.runs(in: text).isEmpty
    }
}
