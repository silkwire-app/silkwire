import Foundation
import os

/// Timing markers for Instruments and `xctrace` (docs/performance-signposts.md).
///
/// Each marker is a named interval in the Points of Interest track, so a recorded session
/// shows exactly how long saving, opening the library, switching rooms and sending took.
/// Names are fixed strings: no message text, titles or paths are ever recorded. When nothing
/// is recording, the system makes these calls nearly free.
enum PerformanceSignposts {
    static let signposter = OSSignposter(subsystem: "app.silkwire", category: .pointsOfInterest)

    /// Times `body` as one interval and returns its result. Errors pass through unchanged.
    static func interval<T>(_ name: StaticString, _ body: () throws -> T) rethrows -> T {
        let state = signposter.beginInterval(name, id: signposter.makeSignpostID())
        defer { signposter.endInterval(name, state) }
        return try body()
    }
    /// For intervals that start and end in different places. End with the same name.
    static func begin(_ name: StaticString) -> OSSignpostIntervalState {
        signposter.beginInterval(name, id: signposter.makeSignpostID())
    }
    static func end(_ name: StaticString, _ state: OSSignpostIntervalState) {
        signposter.endInterval(name, state)
    }
    /// Whether the first-text marker should fire now: the first nonempty reply text for a message,
    /// whichever event carries it (a streamed delta or a whole-text replace). Pure, so it can't
    /// change how the text itself is handled.
    static func shouldMarkFirstText(alreadyMarked: Bool, text: String) -> Bool {
        !alreadyMarked && !text.isEmpty
    }
    /// A single moment, such as the first text of a reply arriving.
    static func event(_ name: StaticString) {
        signposter.emitEvent(name)
    }

    /// One library save, split into its three costs so a recording shows which one dominates.
    /// Order and error behavior are exactly validate, then encode, then write: a failure stops
    /// the save at that step and is rethrown, and nothing is written after a failed step.
    static func persist(validate: () throws -> Void, encode: () throws -> Data, write: (Data) throws -> Void) throws {
        try interval("Save: validate library") { try validate() }
        let data = try interval("Save: encode library") { try encode() }
        try interval("Save: write library") { try write(data) }
    }
}
