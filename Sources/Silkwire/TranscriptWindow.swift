import Foundation

/// Long conversations draw only their most recent messages; "Show earlier"
/// reveals more. The full history stays loaded in memory and saved on disk.
/// This only limits how many rows SwiftUI has to lay out and diff, which keeps
/// typing responsive while replies stream in.
enum TranscriptWindow {
    static let initial = 25
    static let step = 25

    /// The newest `limit` items, in their original order.
    static func visible<T>(_ items: [T], limit: Int) -> ArraySlice<T> {
        items[range(count: items.count, limit: limit)]
    }
    static func range(count: Int, limit: Int) -> Range<Int> {
        max(0, count - max(limit, 0))..<max(count, 0)
    }
    /// How many older items are not being drawn.
    static func hiddenCount(count: Int, limit: Int) -> Int { max(0, count - max(limit, 0)) }
    /// The limit after one "Show earlier": one more step, never past the whole history.
    static func earlier(limit: Int, count: Int) -> Int { max(min(count, limit + step), min(limit, count)) }
    /// New messages arriving while someone reads further up should not push the
    /// rows they are reading out of the window. Arrivals widen the window by exactly as
    /// many rows, so six at once keep the same rows drawn as six one by one. A jump bigger
    /// than the whole drawn window (switching conversations, loading history) does not.
    static func grown(limit: Int, oldCount: Int, newCount: Int, following: Bool) -> Int {
        guard !following, newCount > oldCount, newCount - oldCount <= max(limit, 0) else { return limit }
        return limit + (newCount - oldCount)
    }
    /// While someone reads further up (following paused) nothing drawn above them changes:
    /// the first row drawn before the arrival stays the first row drawn, whatever the batch
    /// size, and the row being read stays drawn. (The room's own rows only: each room's
    /// column is its own view, so a switch never arrives here.)
    static func holding(limit: Int, oldCount: Int, newCount: Int, readingIndex: Int?) -> Int {
        guard newCount > oldCount else { return keeping(limit: limit, readingIndex: readingIndex, count: newCount) }
        let firstDrawn = range(count: oldCount, limit: limit).lowerBound
        return keeping(limit: max(limit, newCount - firstDrawn), readingIndex: readingIndex, count: newCount)
    }
    /// The limit that still draws the row at `readingIndex` (the row being read while
    /// following is paused), however many messages arrived below it.
    static func keeping(limit: Int, readingIndex: Int?, count: Int) -> Int {
        guard let readingIndex, readingIndex >= 0, readingIndex < count else { return limit }
        return max(limit, count - readingIndex)
    }
}
