import SwiftUI

/// A question a teammate wants Jason to answer, with optional choices. It sits in a colored
/// stripe under the message and counts in the room's chip until Jason answers or dismisses it.
/// A click is an ordinary message from Jason. It never approves anything by itself:
/// ask-first actions still go through Silkwire's own permission prompt.
struct JasonAsk: Codable, Equatable {
    var question: String
    var choices: [String]
    var answer: String? = nil
    var answeredAt: Date? = nil
    var dismissed: Bool? = nil
    /// The answer was Jason's own words, written with Write an answer on this question (not a click).
    var typed: Bool? = nil
    /// The asker's permanent teammate ID, recorded when the question was asked and its name was
    /// that teammate's alone (teammate-names-1, round 3). Nil in older questions: those are routed
    /// by name, and never when the name is or was shared (AskAskers).
    var askerID: String? = nil
    var isOpen: Bool { answer == nil && dismissed != true }
}

enum JasonAsks {
    static let marker = "<<ASK_JASON "
    static let questionLimit = 300
    static let choiceLimit = 120
    static let maxChoices = 4
    static let howTo = "When you need the user's decision or answer, end a finished reply with one <<ASK_JASON {\"question\":\"one short question\",\"choices\":[\"short option\",\"short option\"]}>> line (at most one per reply, up to 4 choices, or none for an open question). Silkwire shows the choices under your question in your message; a click reaches you as an ordinary message naming the choice by its number and words (\"2. short option\"), and the room sees it too. The user may also answer in their own words with Write an answer; that reaches you as \"Answering <you>'s question “…”: <words>\" and closes the question. Their other messages close nothing: the question stays open until they answer it or dismiss it. Use it only when you really need their answer, never for information. A click is ordinary conversation, never approval for an ask-first action; those still go through Silkwire's permission prompt."

    struct Extracted: Equatable {
        let text: String
        let ask: JasonAsk?
    }

    static func extract(from reply: String) -> Extracted { parse(reply, streaming: false) }
    static func visibleText(_ reply: String, streaming: Bool) -> String { parse(reply, streaming: streaming).text }

    /// A valid marker never reaches the transcript; an invalid one stays visible, so a
    /// malformed question is seen rather than silently lost. Only the first ask counts.
    private static func parse(_ reply: String, streaming: Bool) -> Extracted {
        guard reply.contains("<<") else { return Extracted(text: reply, ask: nil) }
        var output = "", cursor = reply.startIndex
        var ask: JasonAsk?
        var removed = false
        while let range = reply.range(of: marker, range: cursor..<reply.endIndex) {
            output += reply[cursor..<range.lowerBound]
            var index = range.upperBound
            while index < reply.endIndex, reply[index].isWhitespace { index = reply.index(after: index) }
            if index == reply.endIndex, streaming { return Extracted(text: trimmed(output), ask: ask) }
            guard index < reply.endIndex, reply[index] == "{" else {
                output += reply[range.lowerBound..<index]; cursor = index; continue
            }
            let jsonStart = index
            var depth = 0, inString = false, escaped = false
            repeat {
                let character = reply[index]
                if inString {
                    if escaped { escaped = false }
                    else if character == "\\" { escaped = true }
                    else if character == "\"" { inString = false }
                } else if character == "\"" { inString = true }
                else if character == "{" { depth += 1 }
                else if character == "}" { depth -= 1 }
                index = reply.index(after: index)
            } while index < reply.endIndex && depth > 0
            let jsonEnd = index
            while index < reply.endIndex, reply[index].isWhitespace { index = reply.index(after: index) }
            let suffix = reply[index...]
            if streaming, depth > 0 || suffix.isEmpty || suffix == ">" { return Extracted(text: trimmed(output), ask: ask) }
            guard depth == 0, suffix.hasPrefix(">>"), let parsed = validated(String(reply[jsonStart..<jsonEnd])) else {
                output += reply[range.lowerBound..<jsonEnd]; cursor = jsonEnd; continue
            }
            if ask == nil { ask = parsed }
            removed = true
            cursor = reply.index(index, offsetBy: 2)
        }
        output += reply[cursor...]
        if streaming {
            // The opening of a marker still arriving never flashes on screen.
            for length in stride(from: marker.count - 1, through: 2, by: -1) where output.hasSuffix(marker.prefix(length)) {
                output.removeLast(length); break
            }
        }
        return Extracted(text: removed ? trimmed(output) : output, ask: ask)
    }
    private static func trimmed(_ text: String) -> String {
        var value = text
        while let last = value.last, last.isWhitespace { value.removeLast() }
        return value
    }
    private static func validated(_ json: String) -> JasonAsk? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["question"] as? String else { return nil }
        let question = oneLine(raw)
        let rawChoices = object["choices"] == nil ? [] : object["choices"] as? [String]
        guard !question.isEmpty, question.utf16.count <= questionLimit, let rawChoices, rawChoices.count <= maxChoices else { return nil }
        var choices: [String] = []
        for item in rawChoices {
            let choice = oneLine(item)
            guard !choice.isEmpty, choice.utf16.count <= choiceLimit else { return nil }
            if !choices.contains(where: { $0.caseInsensitiveCompare(choice) == .orderedSame }) { choices.append(choice) }
        }
        return JasonAsk(question: question, choices: choices)
    }
    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    /// What a click on a choice posts in the room: the choice's number as drawn and its words.
    static func answerLine(_ choice: String, number: Int) -> String { "\(number). " + choice }
    /// The choice a click's line names, when it is one of this question's own.
    static func choice(in line: String, of ask: JasonAsk) -> String? {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return ask.choices.enumerated().first { answerLine($0.element, number: $0.offset + 1) == text }?.element
    }
    /// A message as teammates read it in the room's history: a captured question (no longer in
    /// the reply's words) is written back under the reply, so the asker and everyone else can
    /// tell what "2. Folded sheet" answered.
    static func historyText(_ message: Message) -> String {
        let text = ReplyTidy.historyText(message)
        guard let ask = message.ask else { return text }
        let choices = ask.choices.enumerated().map { answerLine($0.element, number: $0.offset + 1) }
        let state = ask.dismissed == true ? " (dismissed)" : ask.answer.map { " (answered: \($0))" } ?? ""
        let line = "[Question for \(UserIdentity.prompt)\(state): " + ask.question + (choices.isEmpty ? "" : " · choices: " + choices.joined(separator: " · ")) + "]"
        return text.isEmpty ? line : text + "\n\n" + line
    }
    static func openCount(_ messages: [Message]) -> Int { messages.reduce(0) { $0 + (($1.ask?.isOpen ?? false) ? 1 : 0) } }
    static func firstOpen(_ messages: [Message]) -> UUID? { messages.first { $0.ask?.isOpen ?? false }?.id }
    /// How an answer begins, so the teammate has its context and Silkwire can recognize it.
    static func opening(author: String, question: String) -> String {
        "Answering \(author)'s question “\(question)”: "
    }
    /// A question closes when an answer to it reaches the room, never before: a send can
    /// still fail, and a draft may never be sent at all. The question Jason acted on comes
    /// first, so a repeated question closes the one he meant; otherwise the newest match.
    /// Jason's answer to this open question, already sent but not yet delivered to the asker
    /// (Jason, Nov 14: the buttons stayed live in that gap). Nil once it closes or fails.
    /// Matched by the question's own id through the answer's request (never by its text), so
    /// two questions worded the same can't both look answered (Eve's review).
    /// The request answering `askID`, searched across every room's in-flight sends.
    static func firstRequest(for askID: UUID, in rooms: [[(String, UUID?)]]) -> String? {
        for room in rooms { if let hit = room.first(where: { $0.1 == askID }) { return hit.0 } }
        return nil
    }
    static func pendingAnswer(for question: Message, requestID: String?, in messages: [Message]) -> String? {
        guard let ask = question.ask, ask.isOpen, let requestID else { return nil }
        guard let sent = messages.last(where: { $0.requestId == requestID && $0.author == ReplyScroll.userAuthor }), sent.state != "failed" else { return nil }
        let opening = Self.opening(author: question.author, question: ask.question)
        let answer = (sent.text.hasPrefix(opening) ? String(sent.text.dropFirst(opening.count)) : sent.text).trimmingCharacters(in: .whitespacesAndNewlines)
        return answer.isEmpty ? nil : answer
    }
    static func settle(_ messages: inout [Message], withSent text: String, target: UUID? = nil, recipients: Set<String>? = nil) {
        // An answer meant for one question closes that question or nothing, never a look-alike.
        let candidates = target.map { id in messages.indices.filter { messages[$0].id == id } } ?? Array(messages.indices.reversed())
        for index in candidates {
            guard let ask = messages[index].ask, ask.isOpen else { continue }
            // A question closes only when the teammate who asked it receives the answer.
            guard recipients?.contains(messages[index].author) ?? true else { continue }
            let opening = Self.opening(author: messages[index].author, question: ask.question)
            let answer: String
            if text.hasPrefix(opening) { answer = text.dropFirst(opening.count).trimmingCharacters(in: .whitespacesAndNewlines) }
            // A click's line ("2. Folded sheet") answers only the question it was sent for.
            else if target != nil, let choice = Self.choice(in: text, of: ask) { answer = choice }
            else { continue }
            guard !answer.isEmpty else { continue }
            messages[index].ask?.answer = answer
            messages[index].ask?.answeredAt = Date()
            // Written with Write an answer (not one of the choices): shown as Jason's own words.
            if text.hasPrefix(opening), !ask.choices.contains(answer) { messages[index].ask?.typed = true }
            return
        }
    }
}

/// Questions polish (Dec 2): a teammate's question drawn inside its own message, under its
/// words. The question, then each choice as a full-width link line ("2. Folded sheet"), wrapped
/// and never cut off, then Dismiss, set apart. Only a real question (an ASK_JASON marker the
/// reply carried) is drawn this way; numbered lists in a reply's words stay plain text.
struct JasonAskChoices: View {
    struct Actions {
        var choose: (String) -> Void
        /// Write an answer: Jason's own words, tied to this question (the draft starts with its opening).
        var write: () -> Void = {}
        var dismiss: () -> Void
        var undo: () -> Void
        var reopen: () -> Void
    }
    let ask: JasonAsk
    let author: String
    /// Nil draws the question read-only: choices as plain text, nothing to click.
    let actions: Actions?
    /// Jason's answer on its way to the asker: shown at once, with nothing left to click.
    var pending: String? = nil
    /// This question's click waiting out its Undo: choices and Dismiss take no second click.
    var click: QuestionClicks.Pending? = nil
    static func deliveringText(_ answer: String, to author: String) -> String { "You answered: \(answer) · delivering to \(author)…" }
    var body: some View {
        if let pending, ask.isOpen { delivering(pending) } else if ask.isOpen { open } else { closed }
    }
    private func delivering(_ answer: String) -> some View {
        Label(Self.deliveringText(answer, to: author), systemImage: "paperplane")
            .font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("Your answer \(answer) is on its way to \(author)")
    }
    private var open: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(ask.question).font(.system(size: 15, weight: .semibold)).foregroundStyle(SilkwireTheme.ink)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("\(author) asks: \(ask.question)")
            ForEach(Array(ask.choices.enumerated()), id: \.offset) { index, choice in
                let line = JasonAsks.answerLine(choice, number: index + 1)
                if let actions {
                    Button { actions.choose(choice) } label: { JasonAskLinkLine(text: line) }
                        .buttonStyle(.plain).disabled(click != nil)
                        .help("Answer \(author): \(line)")
                        .accessibilityLabel("Answer \(author): \(line)")
                        .accessibilityIdentifier("ask.choice.\(index + 1)")
                } else {
                    Text(line).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let click {
                HStack(spacing: 6) {
                    Text(click.line).foregroundStyle(.secondary)
                    Text("·").foregroundStyle(.tertiary)
                    Button("Undo") { actions?.undo() }.buttonStyle(.link).accessibilityIdentifier("ask.undo")
                }.font(.system(size: 13)).padding(.top, 4)
                .accessibilityElement(children: .combine).accessibilityLabel(click.line + " Undo")
            }
            if let actions {
                // Set apart from the choices: a gap and their own quieter line.
                HStack(spacing: 16) {
                    Button("Write an answer", action: actions.write).buttonStyle(.plain)
                        .help("Answer \(author) in your own words. Only this question closes when it's delivered.")
                        .accessibilityIdentifier("ask.write")
                    Button("Dismiss", action: actions.dismiss).buttonStyle(.plain)
                        .help("Close this question without answering").accessibilityIdentifier("ask.dismiss")
                }
                .font(.system(size: 12)).foregroundStyle(.secondary).padding(.top, 10).disabled(click != nil)
            }
        }
        .padding(.top, 4)
    }
    private var closed: some View {
        HStack(spacing: 8) {
            Image(systemName: ask.answer == nil ? "minus.circle" : "checkmark.circle")
            Text(closedText).lineLimit(2)
            Spacer(minLength: 8)
            if let actions { Button("Reopen", action: actions.reopen).buttonStyle(.borderless) }
        }.font(.system(size: 12)).foregroundStyle(.secondary)
    }
    private var closedText: String {
        guard let answer = ask.answer else { return "Dismissed: \(ask.question)" }
        return ask.typed == true ? "You answered in your own words: \(answer)" : "You answered: \(answer)"
    }
}

/// One choice as a link line: full width, wrapped, underlined while the pointer is over it.
struct JasonAskLinkLine: View {
    let text: String
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    var body: some View {
        Text(text).font(.system(size: 15)).underline(hovering && isEnabled)
            .foregroundStyle(SilkwireTheme.accent).opacity(isEnabled ? 1 : 0.45)
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 2).contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}
