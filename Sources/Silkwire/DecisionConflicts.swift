import Foundation

// memory-part2: one decision, one current answer.
//
// 1. Decisions on the same subject that don't contradict each other simply coexist.
// 2. A real conflict (a newer decision contradicts a current one, or its saver names the earlier
//    note it replaces) gets ONE question to the user: "Does this replace …?". Asked once per
//    conflict, kept after it is answered, so later replies and restarts never ask it again.
// 3. Until the user answers, the existing decision stays current and the newer one is pending
//    (labeled, never sent as current). The user's own words outrank a teammate's note: when the
//    newer note is the user's own and the older one a teammate's, the older one waits instead.
//    Yes: the older note is marked replaced. No: both stay current and the question never returns.

/// A note waiting for the user's answer to one question.
struct MemoryPending: Codable, Equatable {
    var question: UUID
    /// The other note in the question.
    var other: UUID
    /// True for the newer note (it may replace `other`); false for an older teammate note on hold
    /// because the newer one is the user's own words.
    var newer: Bool
}

/// Silkwire's question to the user about one conflict. Its ID is also the room message carrying it.
struct MemoryQuestion: Codable, Equatable, Identifiable {
    enum Answer: String, Codable { case replaces, keepsBoth }
    var id: UUID
    var room: UUID
    /// The note it would replace.
    var older: UUID
    /// The newer note, and any later repeat of it, which waits on the same answer.
    var newer: [UUID]
    /// The newer note is the user's own words and the older one a teammate's: the older one waits.
    var olderHeld: Bool
    var askedAt: Date
    var answer: Answer? = nil
    var answeredAt: Date? = nil
    /// Closed without an answer: one side was forgotten, corrected, replaced or marked outdated.
    var closedAt: Date? = nil
    var isOpen: Bool { answer == nil && closedAt == nil }
    /// The notes that are not current while it is open.
    var waiting: [UUID] { olderHeld ? [older] : newer }
    var notes: [UUID] { [older] + newer }
}

enum DecisionConflicts {
    static let kinds: Set<String> = ["decision", "preference"]
    static let author = "Silkwire"
    static let detail = "Memory question"
    static let yes = "Yes, it replaces it"
    static let no = "No, keep both"
    static let newerLabel = "Pending, not current: the user hasn't yet said whether this replaces an earlier decision"
    static let heldLabel = "On hold, not current: the user hasn't yet said whether their newer decision replaces this"
    static let closedText = "Silkwire's question about two saved decisions is closed: one of them was forgotten, corrected, replaced or marked outdated."

    /// The user's own words: their decision, or a note they wrote. A teammate's note quoting them is not.
    static func isUsersWords(_ note: MemoryNote) -> Bool { note.claim == .jasonDecision || note.author == ReplyScroll.userAuthor }
    /// A note that can be part of a conflict right now.
    static func isCandidate(_ note: MemoryNote) -> Bool { kinds.contains(note.kind) && !note.isOutdated }

    // MARK: Reading a decision

    /// Words that only say yes or no to something.
    static let negativeWords: Set<String> = ["scrap", "scrapped", "scrapping", "cancel", "cancelled", "canceled", "drop", "dropped", "remove", "removed", "kill", "killed",
                                            "abandon", "abandoned", "shelve", "shelved", "skip", "skipped", "disable", "disabled", "off", "no", "not", "never", "without",
                                            "stop", "stopped", "nix", "nixed", "ditch", "ditched", "delete", "deleted", "axe", "axed", "none", "cut"]
    static let revivalWords: Set<String> = ["restore", "restored", "reinstate", "reinstated", "revive", "revived", "resume", "resumed", "reenable", "reenabled", "unscrap", "unscrapped"]
    static let revivalPhrases = ["back on", "bring back", "brought back", "bringing back", "is back", "are back", "turn on", "turned on", "switch on", "switched on", "re enable", "re enabled"]
    static let replacePhrases = ["instead of", "no longer", "rather than", "replaces", "replacing", "switch to", "switched to", "changed to", "change to", "from now on"]
    /// Words that say nothing about the subject.
    static let filler: Set<String> = ["user", "jason", "per", "again", "now", "today", "said", "says", "decided", "decision", "agreed", "back", "instead", "longer", "rather",
                                     "replace", "replaces", "replacing", "switch", "switched", "changed", "change", "from", "bring", "brought", "bringing", "turn", "turned", "still", "also", "re", "enable", "enabled"]
    static let units: Set<String> = ["ms", "s", "sec", "secs", "second", "seconds", "min", "mins", "minute", "minutes", "hour", "hours", "day", "days", "px", "pt", "percent", "x",
                                    "character", "characters", "chars", "word", "words", "line", "lines", "fps", "kb", "mb", "gb", "points", "pixels"]

    static func words(_ text: String) -> [String] {
        let lowered = text.lowercased().replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "n't", with: " not").replacingOccurrences(of: "%", with: " percent")
        return lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "#" }).map(String.init).filter { $0 != "#" }
    }
    private static func phrase(_ words: [String]) -> String { " " + words.joined(separator: " ") + " " }
    /// -1 says no (scrap, never, off), +1 brings something back, 0 neither.
    static func polarity(_ text: String) -> Int {
        let w = words(text), joined = phrase(w)
        if w.contains(where: revivalWords.contains) || revivalPhrases.contains(where: { joined.contains(" " + $0 + " ") }) { return 1 }
        return w.contains(where: negativeWords.contains) || joined.contains(" no longer ") ? -1 : 0
    }
    /// Measured values ("150 ms", "40%", "#1F6FEB"), each with its unit.
    static func values(_ text: String) -> Set<String> {
        let w = words(text)
        var out = Set<String>()
        for (i, word) in w.enumerated() {
            if word.hasPrefix("#"), word.count >= 4 { out.insert("color:" + word); continue }
            guard word.first?.isNumber == true else { continue }
            let digits = String(word.prefix { $0.isNumber || $0 == "." })
            let attached = String(word.dropFirst(digits.count))
            let unit = units.contains(attached) ? attached : (i + 1 < w.count && units.contains(w[i + 1]) ? w[i + 1] : "")
            if !unit.isEmpty { out.insert(unit + ":" + digits) }
        }
        return out
    }
    /// What the decision is about: its content words, without yes/no words, values or filler.
    static func subject(_ text: String) -> Set<String> {
        let allowed = MemoryCapsule.queryTerms(text)
        var out = Set<String>()
        for word in words(text) where allowed.contains(word) || allowed.contains(word.replacingOccurrences(of: "#", with: "")) {
            guard !negativeWords.contains(word), !revivalWords.contains(word), !filler.contains(word), !units.contains(word),
                  word.first?.isNumber != true, !word.hasPrefix("#") else { continue }
            out.insert(stem(word))
        }
        return out
    }
    /// Plural and tense endings off, so "plays", "played" and "play" are one word.
    static func stem(_ word: String) -> String {
        if word.count >= 6 && word.hasSuffix("ing") { return String(word.dropLast(3)) }
        if word.count >= 5 && word.hasSuffix("ed") { return String(word.dropLast(2)) }
        if word.count >= 5 && word.hasSuffix("es") && !word.hasSuffix("ses") { return String(word.dropLast(1)) }
        if word.count >= 4 && word.hasSuffix("s") && !word.hasSuffix("ss") { return String(word.dropLast()) }
        return word
    }
    static func replaceCue(_ text: String) -> Bool { let joined = phrase(words(text)); return replacePhrases.contains { joined.contains(" " + $0 + " ") } }
    /// The same subject: at least two content words shared, and most of the smaller note's.
    static func sameSubject(_ a: String, _ b: String) -> Bool {
        let x = subject(a), y = subject(b), shared = x.intersection(y)
        return shared.count >= 2 && Double(shared.count) >= 0.6 * Double(min(x.count, y.count))
    }
    /// Values of one kind that differ ("150 ms" against "200 ms").
    static func valuesDiffer(_ a: String, _ b: String) -> Bool {
        let x = values(a), y = values(b)
        func unit(_ v: String) -> String { String(v.prefix { $0 != ":" }) }
        let common = Set(x.map(unit)).intersection(y.map(unit))
        return common.contains { u in x.filter { unit($0) == u } != y.filter { unit($0) == u } }
    }

    /// Whether `newer` contradicts `older`. Decisions that only share a subject coexist; a conflict is
    /// one statement turned around (scrapped / back on, never / always), the same setting given a
    /// different value, or a newer decision that says it replaces the older one.
    static func contradicts(_ newer: String, _ older: String) -> Bool {
        let a = subject(newer), b = subject(older), shared = a.intersection(b)
        guard shared.count >= 2 else { return false }
        let difference = a.symmetricDifference(b).count
        let p = polarity(newer), q = polarity(older)
        if p != q && (p < 0 || q < 0) && difference <= 1 { return true }
        if valuesDiffer(newer, older) && difference <= 1 { return true }
        return replaceCue(newer) && sameSubject(newer, older)
    }
    /// A later note saying the same as a waiting one: it waits on the same answer, never a new question.
    static func repeats(_ text: String, _ earlier: String) -> Bool {
        (polarity(text) < 0) == (polarity(earlier) < 0) && !valuesDiffer(text, earlier) && sameSubject(text, earlier)
    }

    // MARK: Asking

    struct Asked {
        var project: Project
        /// New questions, each with the words the room message shows.
        var questions: [(question: MemoryQuestion, older: MemoryNote, newer: MemoryNote, saver: String)]
    }
    /// Checks notes just saved in `room` against the Project's current decisions. A repeat of a note
    /// already waiting waits on the same question; a repeat of one the user kept beside its older note
    /// stays current; any other conflict gets its one question.
    static func asking(_ project: Project, saved: [UUID], room: UUID, now: Date = Date()) -> Asked {
        var updated = project
        var memory = updated.memory ?? [], questions = updated.memoryQuestions ?? []
        var asked: [(question: MemoryQuestion, older: MemoryNote, newer: MemoryNote, saver: String)] = []
        func note(_ id: UUID) -> MemoryNote? { memory.first { $0.id == id } }
        for id in saved {
            guard let new = note(id), isCandidate(new), new.pending == nil else { continue }
            let olders = memory.filter { other in
                other.id != new.id && isCandidate(other) && other.pending == nil && other.privateRoom == new.privateRoom && other.createdAt <= new.createdAt
                    && !saved.contains(other.id) && (new.replacesNamed == other.id || contradicts(new.text, other.text))
            }
            for old in olders {
                // The same conflict, asked before: a repeat of its newer note joins it (open) or stays current (answered no).
                if let q = questions.firstIndex(where: { $0.older == old.id && $0.closedAt == nil && $0.answer != .replaces
                    && $0.newer.contains { n in note(n).map { repeats(new.text, $0.text) } ?? false } }) {
                    if questions[q].isOpen && !questions[q].olderHeld && !questions[q].newer.contains(new.id) { questions[q].newer.append(new.id) }
                    continue
                }
                let held = isUsersWords(new) && !isUsersWords(old)
                // One question at a time per waiting note; a note already on hold isn't asked about twice.
                if held && questions.contains(where: { $0.isOpen && $0.waiting.contains(old.id) }) { continue }
                let question = MemoryQuestion(id: UUID(), room: room, older: old.id, newer: [new.id], olderHeld: held, askedAt: now)
                questions.append(question)
                asked.append((question, old, new, new.author))
            }
        }
        updated.memoryQuestions = questions.isEmpty ? nil : questions
        memory = refreshedPending(memory, questions: questions)
        updated.memory = memory
        return Asked(project: updated, questions: asked)
    }
    /// Every note's pending mark, from the open questions: the first open question it waits on.
    static func refreshedPending(_ memory: [MemoryNote], questions: [MemoryQuestion]) -> [MemoryNote] {
        memory.map { note in
            var copy = note
            if let q = questions.first(where: { $0.isOpen && $0.waiting.contains(note.id) }) {
                copy.pending = MemoryPending(question: q.id, other: q.olderHeld ? (q.newer.first ?? q.older) : q.older, newer: !q.olderHeld)
            } else { copy.pending = nil }
            return copy
        }
    }
    /// Questions whose notes changed. A question closes unanswered only when one of its sides is left
    /// with no current note: the older note, or every version of the newer decision, forgotten, outdated
    /// or replaced. A forgotten version leaves it otherwise: fix-1 (Codex), when two teammates saved
    /// versions of one pending decision and one is forgotten, the question stays open and is shown again
    /// naming the version that remains, which still waits. `closed` are the questions whose room message
    /// must say Closed and lose every note's words; `renamed` those still standing whose message named a
    /// forgotten note and must now name the one left.
    struct Settled {
        var project: Project
        var closed: [MemoryQuestion]
        var renamed: [(question: MemoryQuestion, older: MemoryNote, newer: MemoryNote)]
    }
    static func settled(_ project: Project, now: Date = Date()) -> Settled {
        var updated = project
        let memory = updated.memory ?? []
        var questions = updated.memoryQuestions ?? [], closed: [MemoryQuestion] = []
        var renamed: [(question: MemoryQuestion, older: MemoryNote, newer: MemoryNote)] = []
        func note(_ id: UUID) -> MemoryNote? { memory.first { $0.id == id } }
        func current(_ id: UUID) -> Bool { note(id).map { !$0.isOutdated } ?? false }
        for i in questions.indices {
            let forgot = questions[i].notes.contains { note($0) == nil }
            // Forget keeps no words and no IDs: a forgotten version leaves the question's record.
            questions[i].newer.removeAll { note($0) == nil }
            if questions[i].isOpen && (!current(questions[i].older) || !questions[i].newer.contains(where: current)) {
                questions[i].closedAt = now
                closed.append(questions[i])
                continue
            }
            guard forgot else { continue }
            // Still standing (open, or answered with both sides saved): it names what remains.
            if questions[i].closedAt == nil, let older = note(questions[i].older),
               let newer = questions[i].newer.lazy.compactMap({ id in note(id).flatMap { $0.isOutdated ? nil : $0 } }).first
                ?? questions[i].newer.lazy.compactMap(note).first {
                renamed.append((questions[i], older, newer))
            } else {
                closed.append(questions[i])
            }
        }
        updated.memoryQuestions = questions.isEmpty ? nil : questions
        updated.memory = refreshedPending(memory, questions: questions)
        return Settled(project: updated, closed: closed, renamed: renamed)
    }
    /// The user's answer. Yes: the caller then marks the older note replaced (setOutdated).
    static func answered(_ project: Project, question id: UUID, replaces: Bool, now: Date = Date()) -> Project? {
        guard var questions = project.memoryQuestions, let i = questions.firstIndex(where: { $0.id == id && $0.isOpen }) else { return nil }
        questions[i].answer = replaces ? .replaces : .keepsBoth
        questions[i].answeredAt = now
        var updated = project
        updated.memoryQuestions = questions
        updated.memory = refreshedPending(updated.memory ?? [], questions: questions)
        return updated
    }

    // MARK: The room message

    /// A short quote of a note for the question.
    static func quote(_ text: String) -> String { MemoryReplacement.quote(text, limit: 120) }
    /// The question's words: who saved the newer decision, and which note stays current meanwhile.
    static func text(_ question: MemoryQuestion, newer: MemoryNote, saver: String) -> String {
        let who = isUsersWords(newer) ? "You" : MemoryNames.label(saver)
        return "\(who) saved a decision that may replace an earlier one: “\(quote(newer.text))”. "
            + (question.olderHeld ? "Your newer decision is current until you answer; the earlier note waits."
                                  : "The earlier decision stays current until you answer; the newer one is labeled pending.")
    }
    static func message(_ asked: (question: MemoryQuestion, older: MemoryNote, newer: MemoryNote, saver: String)) -> Message {
        var message = Message(author: author, text: text(asked.question, newer: asked.newer, saver: asked.saver),
                              state: "completed", requestId: "memory-question-" + asked.question.id.uuidString.lowercased(), createdAt: asked.question.askedAt)
        message.id = asked.question.id
        message.detail = detail
        message.ask = JasonAsk(question: limitedUTF16("Does this replace “\(quote(asked.older.text))”?", to: JasonAsks.questionLimit), choices: [yes, no])
        return message
    }
    static func isQuestion(_ message: Message) -> Bool { message.author == author && message.detail == detail && message.ask != nil }
}
