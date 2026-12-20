import Foundation

/// Only the current raw provider answer can be parsed as a request. This projection
/// is for people and history, never an input to an execution broker.
struct RoomReply {
    var visible = ""
    private var held = false
    private var segment = ""
    /// Which dispatch of this reply the words came from: 1 is the first, and each one after a tool is
    /// the next.
    private var part = 0
    /// What was visible when the reply went to a tool, until its first new words after it.
    private var opening: String?
    /// The last update carried the first new words after a tool: the reply takes its place now
    /// (TranscriptFlow.placeFirstWords). True for one update only.
    private(set) var resumed = false
    /// The visible words as they came, joined by blank lines: a replacement, or the words after a tool,
    /// start a new one. The first `asked` of them were said before the last tool request.
    private(set) var pieces: [String] = []
    private var asked = 0

    /// Short leftovers before a tool, once there is an answer after it (ReplyTidy.fragments).
    var fragments: [String] {
        ReplyTidy.fragments(before: pieces.prefix(asked), answer: pieces.dropFirst(asked).joined(separator: "\n\n"))
    }

    static func joined(_ previous: String, _ next: String) -> String {
        guard !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return previous }
        if previous.isEmpty || next.hasPrefix(previous) || next.localizedCaseInsensitiveContains("[redacted]") { return next }
        if previous.hasSuffix(next) || previous.hasPrefix(next) { return previous }
        return previous + "\n\n" + next
    }

    /// New words are words beyond the ones already shown, and more than the start of a bare PASS.
    private static func hasNewWords(_ visible: String, after opening: String) -> Bool {
        !TranscriptFlow.couldStillBePass(visible.hasPrefix(opening) ? String(visible.dropFirst(opening.count)) : visible)
    }

    mutating func update(raw: String, delta: String?, part: Int = 0) -> (String, String)? {
        resumed = false
        if part != self.part {
            self.part = part
            asked = pieces.count
            opening = visible.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : visible
        }
        guard let event = advance(raw: raw, delta: delta) else { return nil }
        guard let opening, Self.hasNewWords(visible, after: opening) else { return event }
        self.opening = nil; resumed = true
        // The whole reply, not the last few words: the move and the words that caused it arrive as one.
        return ("replace", visible)
    }

    private mutating func advance(raw: String, delta: String?) -> (String, String)? {
        if let delta, !held, !visible.isEmpty, !delta.contains("<") {
            segment += delta
            visible += delta
            if pieces.isEmpty { pieces = [delta] } else { pieces[pieces.count - 1] += delta }
            return ("delta", delta)
        }
        // A long write can arrive a byte at a time. Skip rescanning its body
        // until a chunk might close it. A replacement always reclassifies.
        if held, let delta, !delta.contains(">"), raw.hasPrefix("<<WORK_PROJECT ") { return nil }
        let words = Self.project(raw)
        held = words != raw || raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let next: String
        if !segment.isEmpty, visible.hasSuffix(segment), words.hasPrefix(segment) {
            next = visible + words.dropFirst(segment.count)
            if pieces.isEmpty { pieces = [next] } else { pieces[pieces.count - 1] += words.dropFirst(segment.count) }
        } else {
            next = Self.joined(visible, words)
            if next == words { pieces = [words]; asked = 0 } else if next != visible { pieces.append(words) }
        }
        segment = words
        guard next != visible else { return nil }
        visible = next
        return ("replace", next)
    }

    /// Withhold an unfinished marker, including one split inside its name.
    /// A delimiter inside a JSON string cannot expose the rest of a payload.
    static func project(_ raw: String) -> String {
        guard raw.contains("<") else { return raw }
        var result = "", cursor = raw.startIndex
        while let index = raw[cursor...].firstIndex(of: "<") {
            result += raw[cursor..<index]
            let tail = raw[index...]
            guard let head = GuestMarker.heads.first(where: { tail.hasPrefix($0) }) else {
                if GuestMarker.heads.contains(where: { $0.hasPrefix(tail) }) { return result }
                result.append("<"); cursor = raw.index(after: index); continue
            }
            cursor = raw.index(index, offsetBy: head.count)
            // Preserve a literal name in an explanation, even without a payload.
            if quoted(raw, at: index), let char = raw[cursor...].first, "`\"'”’".contains(char) {
                result += head.dropFirst(2)
                continue
            }
            var string = false, escaped = false
            while cursor < raw.endIndex {
                let char = raw[cursor]
                if escaped { escaped = false }
                else if string && char == "\\" { escaped = true }
                else if char == "\"" { string.toggle() }
                else if !string && char == ">" && raw[cursor...].hasPrefix(">>") {
                    cursor = raw.index(cursor, offsetBy: 2)
                    if quoted(raw, at: index) { result += String(head.dropFirst(2)) + " request" }
                    break
                }
                cursor = raw.index(after: cursor)
            }
        }
        return result + raw[cursor...]
    }

    static func quoted(_ raw: String, at index: String.Index) -> Bool {
        let prefix = raw[..<index].trimmingCharacters(in: .whitespacesAndNewlines)
        return GuestMarker.quoted(raw, at: index) || prefix.split(separator: "\n").last == ">"
            || prefix.last.map { "\"'“‘".contains($0) } == true
    }
}
