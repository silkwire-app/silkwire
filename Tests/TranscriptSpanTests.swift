import Foundation
import CoreGraphics

// windowed-1: the drawn rows stay near the reader and slide with him (TranscriptSpan), checked on a
// simulated transcript: rows of known heights stacked as the room's VStack stacks them (Show earlier,
// the released block, the drawn rows, 10 pt apart), scrolled by changing the offset. Every slide is
// checked for what Jason would see: the row on screen stays at the same place, some row is on
// screen, and the drawn rows stay bounded. Does not render SwiftUI.
@main struct TranscriptSpanTests {
    static let viewport: CGFloat = 900

    /// The room's document as the transcript lays it out for `drawn`.
    struct Doc {
        let ids: [UUID]
        let heights: [CGFloat]
        var offset: CGFloat = 0
        /// Viewport-space frames of the drawn rows.
        func frames(_ d: TranscriptSpan.Drawn) -> [UUID: CGRect] {
            var y: CGFloat = 14
            if d.hiddenAbove > 0 { y += 30 + TranscriptSpan.spacing }
            if d.spacer > 0 { y += d.spacer + TranscriptSpan.spacing }
            var out: [UUID: CGRect] = [:]
            for i in d.range { out[ids[i]] = CGRect(x: 0, y: y - offset, width: 800, height: heights[i]); y += heights[i] + TranscriptSpan.spacing }
            return out
        }
        /// The top row on screen and its y (ReadingPlace.measure's choice).
        func reader(_ d: TranscriptSpan.Drawn) -> (index: Int, y: CGFloat)? {
            let f = frames(d)
            return d.range.filter { f[ids[$0]].map { $0.maxY > 0 && $0.minY < TranscriptSpanTests.viewport } ?? false }
                .map { ($0, f[ids[$0]]!.minY) }.min { $0.1 < $1.1 }
        }
    }

    static func main() {
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; if ok { print("PASS " + label) } else { failures += 1; print("FAIL " + label) } }
        // Deterministic heights: short, medium and tall replies like the synthetic library.
        var seed: UInt64 = 0xB16
        func next() -> UInt64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return seed >> 33 }
        let n = 4000
        let ids = (0..<n).map { _ in UUID() }
        let heights: [CGFloat] = (0..<n).map { _ in let r = next() % 100; return r < 45 ? CGFloat(60 + next() % 80) : r < 80 ? CGFloat(300 + next() % 500) : CGFloat(1500 + next() % 2500) }

        // Following: the whole window, nothing remembered.
        var span = TranscriptSpan()
        var d = span.drawn(ids, start: n - 25, anchor: n - 1, focus: false, cut: false)
        check(d.range == (n - 25)..<n && d.spacer == 0 && d.newer == 0 && span == TranscriptSpan(), "following draws the newest 25 and keeps no span")

        // Paused near the end of a 25-row window, then 1,000 arrivals (the window held from the same first row).
        span = TranscriptSpan()
        let first = n - 1025
        d = span.drawn(ids, start: first, anchor: first + 10, focus: false, cut: true)
        check(d.range.lowerBound == first && d.count <= TranscriptSpan.most, "paused with 1,025 rows in the window: the first row stays the first drawn")
        check(d.count == TranscriptWindow.initial && d.newer == n - (first + 25), "paused: rows below the reader past a normal window are not drawn (\(d.count) drawn, \(d.newer) newer)")
        let again = span.drawn(ids, start: first, anchor: first + 10, focus: false, cut: true)
        check(again == d, "the cut is kept on the next redraw")

        // Find to message 2,000: the window reaches back to it (start = its index).
        span = TranscriptSpan()
        d = span.drawn(ids, start: 2000, anchor: 2000, focus: true, cut: true)
        check(d.range == 2000..<2025 && d.newer == n - 2025, "Find at 2,000 of 4,000 draws 25 rows, not 2,000 (\(d.range))")
        // The same match inside a window that already reaches far back (Show earlier many times).
        span = TranscriptSpan()
        d = span.drawn(ids, start: 1500, anchor: 2000, focus: true, cut: true)
        check(d.range.lowerBound == 2000 - TranscriptSpan.around && d.count <= TranscriptSpan.most && d.hiddenAbove == 2000 - TranscriptSpan.around,
              "a match far inside a wide window draws \(TranscriptSpan.around) rows above it; the rest wait behind Show earlier (\(d.range))")

        // Scroll down from the Find match to the newest message, then back up. After every scroll,
        // let the span slide until it settles; each slide must leave the reader exactly where he was.
        span = TranscriptSpan()
        var doc = Doc(ids: ids, heights: heights)
        let start = 2000
        d = span.drawn(ids, start: start, anchor: 2000, focus: false, cut: true)
        var maxDrawn = d.count, moved = 0, blank = 0, slides = 0, maxSpan: CGFloat = 0
        func settle() {
            for _ in 0..<20 {
                let before = doc.reader(d)
                let result = span.slide(ids, start: start, frames: doc.frames(d), viewport: viewport, width: 800, cut: true)
                guard result == .changed else { return }
                slides += 1
                d = span.drawn(ids, start: start, anchor: doc.reader(d)?.index, focus: false, cut: true)
                maxDrawn = max(maxDrawn, d.count)
                let f = doc.frames(d)
                if let before, let y = f[ids[before.index]]?.minY, abs(y - before.y) > 0.5 { moved += 1 }
                if doc.reader(d) == nil { blank += 1 }
                let drawnHeight = d.range.reduce(CGFloat(0)) { $0 + heights[$1] + 10 }
                maxSpan = max(maxSpan, drawnHeight)
            }
        }
        var reachedEnd = false
        for _ in 0..<20000 {
            doc.offset += 400
            // The scroll view stops at the end of the document.
            let f = doc.frames(d)
            if let last = d.range.last, let lf = f[ids[last]], lf.maxY + 18 + 64 < viewport, d.newer == 0 { reachedEnd = true; break }
            settle()
            if doc.reader(d) == nil { blank += 1 }
        }
        check(reachedEnd && d.newer == 0 && d.range.upperBound == n, "scrolling down from 2,000 reaches the newest message")
        check(moved == 0, "no slide moved the row on screen (\(slides) slides)")
        check(blank == 0, "some row was on screen after every scroll and slide")
        check(span.releasedRows > 1500, "rows scrolled far past were released (\(span.releasedRows) rows stand in as one block)")
        check(maxDrawn <= 140, "drawn rows stayed bounded while sliding (most \(maxDrawn))")
        check(maxSpan <= viewport * 12 + 26 * 4000, "the drawn rows' height stayed bounded (\(Int(maxSpan)) pt)")
        let spacerAtEnd = d.spacer

        moved = 0; blank = 0; var reachedTop = false
        for _ in 0..<20000 {
            doc.offset -= 400
            if doc.offset <= 0 { doc.offset = 0; settle(); reachedTop = true; break }
            settle()
            if doc.reader(d) == nil { blank += 1 }
        }
        check(reachedTop && span.released.isEmpty && d.range.lowerBound == start, "scrolling back up brings every released row back (spacer \(Int(spacerAtEnd)) pt -> \(Int(d.spacer)))")
        check(moved == 0 && blank == 0, "on the way up nothing on screen moved and no screen was empty")
        check(maxDrawn <= 140, "and the drawn rows stayed bounded (most \(maxDrawn))")

        // The column changes width while rows are released: their heights no longer hold.
        span = TranscriptSpan(); doc.offset = 0
        d = span.drawn(ids, start: start, anchor: 2000, focus: false, cut: true)
        for _ in 0..<3000 where span.released.isEmpty { doc.offset += 400; settle() }
        let lower = span.top.flatMap { ids.firstIndex(of: $0) }
        check(!span.released.isEmpty, "rows were released before the width change")
        check(span.slide(ids, start: start, frames: doc.frames(d), viewport: viewport, width: 700, cut: true) == .hideReleased(start: lower ?? -1) && span.released.isEmpty,
              "a new width hides the released rows above the window instead of trusting their old heights")

        // Released rows must still be the rows right above the top: a deletion among them drops the block.
        span = TranscriptSpan(); doc.offset = 0
        d = span.drawn(ids, start: start, anchor: 2000, focus: false, cut: true)
        for _ in 0..<3000 where span.released.isEmpty { doc.offset += 400; settle() }
        check(!span.released.isEmpty, "rows were released before the deletion")
        var edited = ids; edited.remove(at: start + 3)
        let resolved = span.resolve(edited, start: start)
        check(span.released.isEmpty && resolved.releasedFrom == nil, "a message removed among the released rows drops the released block (no wrong height is kept)")

        // Load earlier ten times while reading at the window's first row: the window reaches back, and
        // slides keep the drawn rows near the reader (the rows below him are let go).
        // Rows of 400 pt: at the document's top a screen shows two or three of them, so a trim there
        // reaches the row that was first in view (as in the app with tall replies).
        span = TranscriptSpan()
        var windowStart = n - 25
        doc = Doc(ids: ids, heights: Array(repeating: 400, count: n))
        d = span.drawn(ids, start: windowStart, anchor: windowStart, focus: false, cut: true)
        var maxEarlier = 0, keptLanding = true
        for _ in 0..<10 {
            // Jason scrolls up to Show earlier (the document's top); the first drawn row is in view.
            doc.offset = 0
            let reading = d.range.lowerBound
            windowStart -= TranscriptWindow.step
            span.top = nil; span.released = []; span.keep = ids[reading]
            d = span.drawn(ids, start: windowStart, anchor: reading, focus: false, cut: true)
            // Before the app's scroll back to that row lands, the view still sits at the document's
            // top, over the earlier rows: layouts there must not cut the row it is about to land on.
            for _ in 0..<5 { if span.slide(ids, start: windowStart, frames: doc.frames(d), viewport: viewport, width: 800, cut: true) == .changed { d = span.drawn(ids, start: windowStart, anchor: doc.reader(d)?.index, focus: false, cut: true) } }
            if !d.range.contains(reading) { keptLanding = false }
            // The app then scrolls the row that was first back to the top.
            let f = doc.frames(d); doc.offset += (f[ids[reading]]?.minY ?? 0)
            if f[ids[reading]] == nil { keptLanding = false }
            for _ in 0..<20 { guard span.slide(ids, start: windowStart, frames: doc.frames(d), viewport: viewport, width: 800, cut: true) == .changed else { break }; d = span.drawn(ids, start: windowStart, anchor: doc.reader(d)?.index, focus: false, cut: true) }
            maxEarlier = max(maxEarlier, d.count)
        }
        check(keptLanding, "after each Show earlier the row that was first in view stays drawn until the room has scrolled back to it")
        check(span.keep == nil, "and once it is on screen it is no longer held")
        check(windowStart == n - 275 && d.range.lowerBound == windowStart, "ten Show earlier reach 250 rows further back")
        check(maxEarlier <= 2 * TranscriptSpan.most, "and the drawn rows stay bounded (most \(maxEarlier), not 275)")
        d = span.drawn(ids, start: n - 25, anchor: n - 1, focus: false, cut: false)
        check(d.range == (n - 25)..<n && span == TranscriptSpan(), "Latest: the normal window again, and the span is forgotten")

        // windowed-resize-1: a width change holds the row being read (resizeHold) until it is on screen
        // again; while held, no trim releases it or any row below it.
        do {
            let ids = (0..<120).map { _ in UUID() }
            var span = TranscriptSpan()
            let frames: (Int, CGFloat) -> [UUID: CGRect] = { reader, y in
                var out: [UUID: CGRect] = [:]; for i in 0..<120 { out[ids[i]] = CGRect(x: 0, y: y + CGFloat(i - reader) * 210, width: 600, height: 200) }; return out
            }
            _ = span.drawn(ids, start: 0, anchor: 10, focus: false, cut: true); span.end = nil
            _ = span.slide(ids, start: 0, frames: frames(10, 0), viewport: 900, width: 600, cut: true)
            check(span.reading == ids[10] && span.resizeHold == nil, "the row read is noted at every layout, nothing held before a width change")
            // The column widens; the screen now shows rows ~40 below (row 10 far above it).
            _ = span.slide(ids, start: 0, frames: frames(10, -8400), viewport: 900, width: 700, cut: true)
            check(span.resizeHold == ids[10], "a new width holds the row that was being read")
            for _ in 0..<10 { _ = span.slide(ids, start: 0, frames: frames(10, -8400), viewport: 900, width: 700, cut: true) }
            let top = span.top.flatMap { ids.firstIndex(of: $0) } ?? 0
            check(top <= max(0, 10 - TranscriptSpan.around) && span.releasedRows <= max(0, 10 - TranscriptSpan.around), "while held, trims release nothing at or within \(TranscriptSpan.around) rows of it (top \(top))")
            _ = span.slide(ids, start: 0, frames: frames(10, 0), viewport: 900, width: 700, cut: true)
            check(span.resizeHold == nil, "back on screen (the re-seat landed): the hold ends")
        }

        print("\(checks - failures) of \(checks) checks passed")
        if failures > 0 { exit(1) }
    }
}
