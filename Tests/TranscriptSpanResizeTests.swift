import Foundation
import CoreGraphics

// windowed-resize-1: a width change while a question or Find match is open must keep the row Jason
// is reading, not just the question or match (windowed app checks v1: with the question bar on
// Question 4 and Jason reading ~40 rows below it, every narrow <-> wide resize after the first
// moved him back to a row near the question).
//
// Simulates the transcript as TranscriptSpanTests does (rows of known heights, stacked 10 pt apart
// under Show earlier and the released block), at two column widths: rows are 30% taller narrow.
// The app's part is modelled as SilkwireApp does it: the anchor passed to `drawn` is the match or
// question while one is open, else the row being read; `.hideReleased` moves the window's start
// to the first drawn row, but never below the match or question (displayLimit reaches it); after
// a resize the room scrolls the row being read back to where it sat (the resize re-seat).
// Uses only the API that e6ef806 has, so it fails there and passes with the fix.
@main struct TranscriptSpanResizeTests {
    static let viewport: CGFloat = 900

    struct Doc {
        let ids: [UUID]
        let base: [CGFloat]
        var width: CGFloat = 600
        var offset: CGFloat = 0
        func height(_ i: Int) -> CGFloat { width == 600 ? base[i] : (base[i] * 1.3).rounded() }
        func frames(_ d: TranscriptSpan.Drawn) -> [UUID: CGRect] {
            var y: CGFloat = 14
            if d.hiddenAbove > 0 { y += 30 + TranscriptSpan.spacing }
            if d.spacer > 0 { y += d.spacer + TranscriptSpan.spacing }
            var out: [UUID: CGRect] = [:]
            for i in d.range { out[ids[i]] = CGRect(x: 0, y: y - offset, width: width, height: height(i)); y += height(i) + TranscriptSpan.spacing }
            return out
        }
        func docHeight(_ d: TranscriptSpan.Drawn) -> CGFloat {
            guard let last = d.range.last, let f = frames(d)[ids[last]] else { return 0 }
            return f.maxY + offset + 18 + 64
        }
        /// The top row on screen and its y (ReadingPlace.measure's choice).
        func reader(_ d: TranscriptSpan.Drawn) -> (index: Int, y: CGFloat)? {
            let f = frames(d)
            return d.range.filter { f[ids[$0]].map { $0.maxY > 0 && $0.minY < TranscriptSpanResizeTests.viewport } ?? false }
                .map { ($0, f[ids[$0]]!.minY) }.min { $0.1 < $1.1 }
        }
    }

    /// One room being read, the app's side of the span.
    struct Room {
        var span = TranscriptSpan()
        var doc: Doc
        var start: Int
        let focus: Int?
        var d = TranscriptSpan.Drawn(range: 0..<0, spacer: 0, hiddenAbove: 0, newer: 0)
        var lastReader: Int?
        var moved = 0, lost = 0, blank = 0
        mutating func redraw() {
            d = span.drawn(doc.ids, start: start, anchor: focus ?? lastReader, focus: focus != nil, cut: true)
        }
        /// Every measured layout slides the span; nothing on screen may move.
        mutating func settle() {
            for _ in 0..<40 {
                let before = doc.reader(d)
                lastReader = before?.index ?? lastReader
                let result = span.slide(doc.ids, start: start, frames: doc.frames(d), viewport: TranscriptSpanResizeTests.viewport, width: doc.width, cut: true)
                guard result == .changed else { return }
                redraw()
                let f = doc.frames(d)
                if let before {
                    if let y = f[doc.ids[before.index]]?.minY { if abs(y - before.y) > 0.5 { moved += 1 } } else { lost += 1 }
                }
                if doc.reader(d) == nil { blank += 1 }
            }
        }
        mutating func scroll(_ dy: CGFloat) {
            doc.offset = max(0, min(doc.offset + dy, doc.docHeight(d) - TranscriptSpanResizeTests.viewport))
            settle()
        }
        /// Show earlier as the app does it with no released rows: the window reaches 25 rows back, the
        /// span draws from the window's start keeping the row first in view, and the room scrolls
        /// back to that row.
        mutating func showEarlier() {
            guard let first = doc.reader(d) else { return }
            start = max(0, start - TranscriptWindow.step)
            span.top = nil; span.released = []; span.releasedWidth = nil; span.keep = doc.ids[first.index]
            redraw()
            if let y = doc.frames(d)[doc.ids[first.index]]?.minY { doc.offset += y - first.y }
            settle()
        }
        /// Width change, then the resize re-seat. Returns what Jason saw.
        mutating func resize(to width: CGFloat) -> (drawn: Bool, sameRow: Bool, dy: CGFloat, onScreen: Bool, from: Int, to: Int?) {
            guard let before = doc.reader(d) else { return (false, false, 0, false, -1, nil) }
            doc.width = width
            // The first layout at the new width: released heights no longer hold.
            if case .hideReleased(let first) = span.slide(doc.ids, start: start, frames: doc.frames(d), viewport: TranscriptSpanResizeTests.viewport, width: width, cut: true) {
                start = focus.map { min(first, $0) } ?? first
            }
            redraw()
            // Layouts before the re-seat lands: the rows reflowed under the old offset, so the screen
            // shows some other row (the app passes that row as the reader). Any number of these must
            // leave the row being read drawn.
            for _ in 0..<3 {
                doc.offset = max(0, min(doc.offset, doc.docHeight(d) - TranscriptSpanResizeTests.viewport))
                lastReader = doc.reader(d)?.index ?? lastReader
                if span.slide(doc.ids, start: start, frames: doc.frames(d), viewport: TranscriptSpanResizeTests.viewport, width: width, cut: true) == .changed { redraw() }
            }
            let drawn = d.range.contains(before.index)
            // The re-seat: the row being read back at its y.
            if let y = doc.frames(d)[doc.ids[before.index]]?.minY { doc.offset += y - before.y }
            lastReader = before.index
            settle()
            guard let after = doc.reader(d) else { return (drawn, false, 0, false, before.index, nil) }
            let f = doc.frames(d)
            let dy = (f[doc.ids[before.index]]?.minY).map { $0 - before.y } ?? .infinity
            // Within one row: the same row at the same place, or the next row once the row read has
            // scrolled off the top edge by less than its height.
            let same = after.index == before.index ? abs(dy) <= 0.5 : (abs(after.index - before.index) == 1 && abs(dy) < doc.height(before.index))
            return (drawn, same, dy, true, before.index, after.index)
        }
    }

    static func main() {
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; if ok { print("PASS " + label) } else { failures += 1; print("FAIL " + label) } }
        var seed: UInt64 = 0x5121
        func next() -> UInt64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return seed >> 33 }
        let n = 4000
        let ids = (0..<n).map { _ in UUID() }
        let heights: [CGFloat] = (0..<n).map { _ in let r = next() % 100; return r < 45 ? CGFloat(60 + next() % 80) : r < 80 ? CGFloat(300 + next() % 500) : CGFloat(1500 + next() % 2500) }
        let target = 2201

        func resizes(_ room: inout Room, _ label: String) {
            var drawn = 0, same = 0, onScreen = 0, withReleased = 0
            var notes: [String] = []
            for k in 1...8 {
                // Odd resizes: read on until rows are released above (the width change hides them);
                // even resizes: right after the last one, nothing released.
                if k % 2 == 1 { for _ in 0..<3000 where room.span.released.isEmpty { room.scroll(400) } }
                if !room.span.released.isEmpty { withReleased += 1 }
                let r = room.resize(to: k % 2 == 1 ? 464 : 600)
                if r.drawn { drawn += 1 }; if r.sameRow { same += 1 }; if r.onScreen { onScreen += 1 }
                if !r.sameRow { notes.append("#\(k) \(r.from)->\(r.to.map(String.init) ?? "none") dy \(r.dy.isFinite ? String(Int(r.dy)) : "-")") }
            }
            check(withReleased >= 4 && withReleased < 8, "\(label): resizes with rows released above and with none (\(withReleased) of 8 with)")
            check(drawn == 8, "\(label): the row being read stays drawn through every width change (\(drawn)/8)")
            check(same == 8, "\(label): the same reading position within a row after every resize (\(same)/8) \(notes.joined(separator: ", "))")
            check(onScreen == 8 && room.blank == 0, "\(label): a row on screen after every resize and slide")
            check(room.lost == 0 && room.moved == 0, "\(label): no slide moved or dropped the row on screen (moved \(room.moved), lost \(room.lost))")
        }

        // 1. A question or Find match open, Jason reading ~40 rows below it with rows released above.
        //    (The span treats a question and a Find match alike: `focus`.)
        do {
            var room = Room(doc: Doc(ids: ids, base: heights), start: target, focus: target)
            room.redraw(); room.settle()
            check(room.d.range.contains(target) && room.doc.reader(room.d)?.index == target, "below: the question is drawn and on screen after the jump")
            for _ in 0..<3000 where (room.doc.reader(room.d)?.index ?? 0) < target + 40 || room.span.released.isEmpty { room.scroll(400) }
            let reader = room.doc.reader(room.d)?.index ?? -1
            let top = room.span.top.flatMap { ids.firstIndex(of: $0) } ?? -1
            check(reader >= target + 40 && !room.span.released.isEmpty && top > target, "below: reading at \(reader), rows released above, the question among them (top \(top))")
            check(room.moved == 0 && room.lost == 0 && room.blank == 0, "below: scrolling away from the question kept every row on screen in place")
            resizes(&room, "below the question")
        }

        // 2. A question or Find match open, Jason reading ~60 rows above it (Show earlier, then down).
        do {
            var room = Room(doc: Doc(ids: ids, base: heights), start: target, focus: target)
            room.redraw(); room.settle()
            for _ in 0..<12 { room.scroll(-100_000); room.showEarlier() }
            check(room.start == target - 12 * TranscriptWindow.step, "above: twelve Show earlier reach \(12 * TranscriptWindow.step) rows above the question (start \(room.start))")
            for _ in 0..<3000 where (room.doc.reader(room.d)?.index ?? 0) < target - 60 || room.span.released.isEmpty { room.scroll(400) }
            let reader = room.doc.reader(room.d)?.index ?? -1
            check(reader >= target - 60 && reader < target - 30 && !room.span.released.isEmpty, "above: reading at \(reader), above the question, rows released above")
            check(room.moved == 0 && room.lost == 0 && room.blank == 0, "above: reading above the question kept every row on screen in place (moved \(room.moved), lost \(room.lost))")
            resizes(&room, "above the question")
        }

        // 3. Neither: reading paused ~40 rows into a window reached by Show earlier.
        do {
            var room = Room(doc: Doc(ids: ids, base: heights), start: target, focus: nil)
            room.redraw(); room.settle()
            for _ in 0..<3000 where (room.doc.reader(room.d)?.index ?? 0) < target + 40 || room.span.released.isEmpty { room.scroll(400) }
            check(!room.span.released.isEmpty, "neither: rows released above the reader")
            resizes(&room, "no question or match")
        }

        // 4. Nothing released, tall rows just above the row being read, and the column widens: the
        //    rows above shrink by thousands of points, so under the old offset the screen shows rows
        //    ~40 below him. Layouts there (drawing more, then trimming) must not release his row
        //    before the re-seat brings it back (app smoke: question open, reader above it, 2047->2089).
        for focus in [Int?.none, 300] {
            let tall: [CGFloat] = (0..<400).map { i in (88..<100).contains(i) ? 3000 : 100 }
            var room = Room(doc: Doc(ids: Array(ids[0..<400]), base: tall, width: 464), start: 88, focus: focus)
            if focus != nil {
                // The question was shown first, then Jason read back up to row 100.
                room.span = TranscriptSpan(); room.d = room.span.drawn(room.doc.ids, start: 88, anchor: 300, focus: true, cut: true)
                room.doc.offset = (room.doc.frames(room.d)[room.doc.ids[300]]?.minY ?? 0) - 100; room.settle()
                room.span.top = nil; room.span.released = []; room.span.end = nil; room.span.keep = nil
            }
            room.lastReader = 100; room.redraw()
            room.doc.offset = (room.doc.frames(room.d)[room.doc.ids[100]]?.minY ?? 0) + 50
            room.settle()
            let reading = room.doc.reader(room.d)?.index
            let r = room.resize(to: 600)
            let label = focus == nil ? "no question or match" : "question open below"
            check(reading != nil && r.drawn && r.sameRow, "\(label), tall rows above, column widens with nothing released: row \(reading.map(String.init) ?? "-") stays drawn and in place (drawn \(r.drawn), \(r.from)->\(r.to.map(String.init) ?? "none"))")
        }

        print("\(checks - failures) of \(checks) checks passed")
        if failures > 0 { exit(1) }
    }
}
