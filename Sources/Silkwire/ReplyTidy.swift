import SwiftUI

/// What a reply keeps under its closed Details: garbled requests and Silkwire's notes about them,
/// failed web checks, and short pieces of words said before a tool. Saved with the message.
/// A message with none of this set was finished by an older Silkwire; those are tidied only where they
/// are shown and where history is sent out, never rewritten.
struct ReplyDetails: Codable, Equatable {
    struct Note: Codable, Equatable {
        enum Kind: String, Codable { case request, web, words, repeated }
        var kind: Kind
        var text: String
        /// What the teammate sent, for a garbled request.
        var sent: String? = nil
    }
    /// Paragraphs of the saved text shown here instead, in order. The saved text still has them.
    var fragments: [String] = []
    var notes: [Note] = []

    static let sentLimit = 2000, noteLimit = 40
    mutating func add(_ note: Note) {
        guard !notes.contains(note), notes.count < Self.noteLimit else { return }
        notes.append(note)
    }
}

/// Beta 17, "quiet the machinery": what stays in the bubble, and what moves to Details.
enum ReplyTidy {
    static func couldNotFinish(_ name: String) -> String { name + " couldn't finish this." }
    static let repeating = "Stopped: the reply kept repeating the same characters."

    // MARK: Words before a tool

    /// A few words that are plainly not a sentence ("definitions?"). Anything that could be meant as
    /// said (an answer, "on it", a name, a heading, a mention, a file) is not one: when unsure, it shows.
    static func isFragment(_ text: String) -> Bool {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, words.count <= 40, !words.contains("\n"), let first = words.first, first.isLetter, first.isLowercase else { return false }
        guard words.allSatisfy({ $0.isLetter || $0 == " " || $0 == "'" || $0 == "’" || $0 == "-" || ".?!…,".contains($0) }) else { return false }
        // Ends like a sentence, or goes on to another: said, not left over. A question mark alone doesn't tell.
        guard words.last != ".", words.last != "!", words.last != "…", !words.dropLast().contains(where: { ".?!…".contains($0) }) else { return false }
        let parts = words.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" && $0 != "’" && $0 != "-" }).map { $0.replacingOccurrences(of: "’", with: "'") }
        guard (1...4).contains(parts.count), let opener = parts.first else { return false }
        return !said.contains(opener) && !opener.hasSuffix("ing") && !parts.contains { ["is", "are", "was", "it's", "i", "i'm", "i'll", "we", "you", "that's"].contains($0) }
    }
    /// First words of things people do say on their own.
    private static let said: Set<String> = [
        "yes", "yep", "yeah", "yup", "no", "nope", "nah", "ok", "okay", "sure", "done", "right", "true", "false", "fixed", "agreed", "correct", "exactly", "thanks", "thank", "please", "sorry",
        "hi", "hey", "hello", "morning", "good", "great", "nice", "fair", "cool", "got", "noted", "understood", "ready", "found", "still", "almost", "maybe", "probably", "definitely", "absolutely",
        "on", "one", "just", "let", "let's", "will", "here", "there", "now", "next", "first", "then", "also", "so", "and", "but", "or", "because", "if", "wait", "hm", "hmm", "ah", "oh", "well",
        "why", "what", "what's", "how", "who", "when", "where", "which", "whose", "really", "anything", "any", "could", "can", "can't", "would", "should", "shall", "do", "does", "did", "don't", "didn't",
        "have", "has", "am", "may", "might", "must", "not", "never", "nothing", "none", "all", "short", "quick", "tl", "pass", "try", "look", "check", "see", "read", "open", "run", "stop", "go", "give", "take", "back", "working", "same",
    ]
    /// An answer: words of its own, more than another fragment or a Pass.
    static func isAnswer(_ text: String) -> Bool {
        let words = RunawayText.collapsed(text, runs: RunawayText.runs(in: text), with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        return words.contains { $0.isLetter || $0.isNumber } && !OpenFloor.isPass(words) && words != ConversationStore.passedText && !isFragment(words)
    }
    /// A teammate who starts its sentences in lower case may have meant those words as one.
    static func writesInLowerCase(_ answer: String) -> Bool { answer.first { $0.isLetter }?.isLowercase == true }

    /// The fragments among the words said before a tool request, once there is an answer after it.
    /// Only the last paragraph before a request or replacement can be one, and never after a colon.
    static func fragments(before pieces: ArraySlice<String>, answer: String) -> [String] {
        guard isAnswer(answer), !writesInLowerCase(answer) else { return [] }
        return pieces.compactMap { piece in
            let paragraphs = paragraphs(piece)
            guard let last = paragraphs.last, isFragment(last), paragraphs.dropLast().last?.hasSuffix(":") != true else { return nil }
            return last
        }
    }
    private static func paragraphs(_ text: String) -> [String] {
        text.components(separatedBy: "\n\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    /// `text` without these paragraphs, each taken out once, in order. Code is never opened up.
    static func removing(_ fragments: [String], from text: String) -> (text: String, removed: [String]) {
        guard !fragments.isEmpty else { return (text, []) }
        var paragraphs = text.components(separatedBy: "\n\n"), at = 0, removed: [String] = [], fenced = false
        for fragment in fragments {
            var i = at, inside = fenced
            while i < paragraphs.count {
                if !inside, paragraphs[i].trimmingCharacters(in: .whitespacesAndNewlines) == fragment { break }
                if paragraphs[i].components(separatedBy: "```").count % 2 == 0 { inside.toggle() }
                i += 1
            }
            guard i < paragraphs.count else { continue }
            paragraphs.remove(at: i); removed.append(fragment); at = i; fenced = inside
        }
        guard !removed.isEmpty else { return (text, []) }
        return (paragraphs.joined(separator: "\n\n").trimmingCharacters(in: .newlines), removed)
    }

    // MARK: Notices

    /// Silkwire's own lines about a request it couldn't read. Each one quotes a request to copy, which no
    /// refusal the user can act on does.
    static func isGarbledNotice(_ line: String) -> Bool {
        !line.hasPrefix(guestRefusal) && (line.contains("<<") || line.hasPrefix("The workspace request must stand alone"))
    }
    /// Also written when every tool is switched off, which the user can change: an older one still shows.
    private static let guestRefusal = "No operation ran. A tool request must be valid, allowed and stand alone."

    // MARK: Messages

    /// A teammate's words. Yours, Builder's and Silkwire's are never touched.
    static func applies(to message: Message) -> Bool {
        message.author != ReplyScroll.userAuthor && message.author != "Builder" && TeammateAuthors.agent(for: message.author) != nil
    }
    private static func cleaned(_ text: String, fragments: [String], mark: String) -> (text: String, removed: [String], runs: [RunawayText.Run]) {
        let runs = RunawayText.runs(in: text)
        let short = runs.isEmpty ? text : RunawayText.collapsed(text, runs: runs, with: mark)
        let words = removing(fragments, from: short)
        return (words.text, words.removed, runs)
    }
    /// A message an older Silkwire finished doesn't say what came before a tool. Only a question left
    /// over as its first line, with an answer under it, is sure enough.
    private static func olderFragments(_ message: Message) -> [String] {
        guard message.replyDetails == nil, message.state == "completed", let cut = message.text.range(of: "\n\n") else { return [] }
        let first = message.text[..<cut.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines), rest = String(message.text[cut.upperBound...])
        guard first.hasSuffix("?"), isFragment(first), isAnswer(rest), !writesInLowerCase(rest) else { return [] }
        return [first]
    }
    /// The message as it is drawn. Repeating it changes nothing.
    static func shown(_ message: Message) -> Message {
        guard applies(to: message) else { return message }
        var result = message, details = message.replyDetails ?? ReplyDetails(), older: [ReplyDetails.Note] = []
        let tidy = cleaned(message.text, fragments: message.replyDetails?.fragments ?? olderFragments(message), mark: "…")
        result.text = tidy.text
        if message.replyDetails == nil { tidyOlder(&result, &older) }
        guard !tidy.removed.isEmpty || !tidy.runs.isEmpty || !older.isEmpty else { return result }
        details.fragments = []
        details.notes = tidy.removed.map { .init(kind: .words, text: $0) } + older + details.notes + tidy.runs.map { .init(kind: .repeated, text: $0.note) }
        result.replyDetails = details
        return result
    }
    /// Notices an older Silkwire left in the bubble.
    private static func tidyOlder(_ message: inout Message, _ notes: inout [ReplyDetails.Note]) {
        if let notice = message.workspaceNotice {
            let lines = notice.split(separator: "\n").map(String.init), garbled = lines.filter(isGarbledNotice)
            if !garbled.isEmpty {
                let rest = lines.filter { !isGarbledNotice($0) }.joined(separator: "\n")
                if message.detail == notice { message.detail = rest.isEmpty ? nil : rest }
                message.workspaceNotice = rest.isEmpty ? nil : rest
                notes += garbled.map { .init(kind: .request, text: $0) }
            }
        }
        let name = message.author
        if let detail = message.detail, detail.hasPrefix("Stopped after 3 malformed requests in a row") || detail.hasPrefix("Three malformed computer requests in a row") {
            notes.append(.init(kind: .request, text: detail)); message.detail = couldNotFinish(name)
        }
    }
    /// The words of a message as teammates read them: no fragments, no repeated text. Empty when
    /// nothing a teammate said is left.
    static func historyText(_ message: Message) -> String {
        guard applies(to: message) else { return message.text }
        if message.replyDetails == nil, message.text.hasPrefix(guestRefusal) { return "" }  // Silkwire's words, not the teammate's
        return said(message.text, fragments: message.replyDetails?.fragments ?? olderFragments(message))
    }
    static func said(_ text: String, fragments: [String]) -> String {
        let tidy = cleaned(text, fragments: fragments, mark: "")
        return tidy.runs.isEmpty ? tidy.text : tidy.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// There were words, and tidying left none: the message is not part of history.
    static func leavesNothing(_ message: Message) -> Bool {
        !message.text.isEmpty && message.ask == nil && historyText(message).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

extension Message {
    /// Puts one thing under this reply's Details while it is being written.
    mutating func tuck(_ note: ReplyDetails.Note) {
        guard state == "streaming" else { return }
        var details = replyDetails ?? ReplyDetails(); details.add(note); replyDetails = details
    }
    /// The room's "replyDetail" event: a request that couldn't be read, and the note about it.
    mutating func tuck(_ event: [String: Any]) {
        guard let note = event["message"] as? String, !note.isEmpty else { return }
        tuck(.init(kind: .request, text: note, sent: event["sent"] as? String))
    }
    /// The reply ended: the pieces said before a tool that its answer replaced.
    mutating func finishDetails(_ event: [String: Any]) {
        var details = replyDetails ?? ReplyDetails()
        details.fragments = event["fragments"] as? [String] ?? []
        replyDetails = details
    }
}

/// A web check's card: the two lines people read stay above the picture, the rest is in Details.
struct WebCheckCard: Equatable {
    static let author = "Web inspection"
    let lead: String
    let details: [String]

    /// A check that didn't work has no card (it is in the teammate's reply). An older one is kept with
    /// the other behind-the-scenes lines.
    static func isFailed(_ message: Message) -> Bool { message.author == author && message.state == "failed" }
    init?(_ message: Message) {
        guard message.author == Self.author, message.state != "failed" else { return nil }
        let lines = message.text.components(separatedBy: "\n")
        let titled = lines.count > 1 && lines[1].hasPrefix("Title: ")
        lead = lines.prefix(titled ? 2 : 1).joined(separator: "\n")
        details = lines.dropFirst(titled ? 2 : 1).map { $0.hasPrefix("- ") ? String($0.dropFirst(2)) : $0 }.filter { !$0.isEmpty } + [message.detail].compactMap { $0 }.filter { !$0.isEmpty }
    }
}

/// The closed Details of a reply or a web card.
struct QuietDetails: View {
    struct Line: Equatable { var text: String; var sent: String? = nil }
    let lines: [Line]
    @State private var expanded = false

    init(_ lines: [String]) { self.lines = lines.map { Line(text: $0) } }
    init(_ details: ReplyDetails) {
        lines = details.notes.map { note in
            switch note.kind {
            case .words: return Line(text: "Before using a tool: “" + note.text + "”")
            default: return Line(text: note.text, sent: note.sent)
            }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // The whole row opens it, not only the triangle.
            Button { expanded.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).rotationEffect(.degrees(expanded ? 90 : 0))
                    Text("Details")
                }.padding(.vertical, 2).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel("Details").accessibilityValue(expanded ? "Open" : "Closed")
            if expanded {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if let sent = line.sent {
                        Text(verbatim: sent).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.system(size: 12)).foregroundStyle(SilkwireTheme.inkSoft)
    }
}
