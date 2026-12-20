import Foundation

/// Durable turn policy for one user message in one room. Follow-ups share
/// an allowance. Initial turns are owed separately.
struct ConversationRounds: Codable, Equatable {
    static let choices = [1, 2, 3, 5]
    static func setting(_ value: Int?) -> Int { choices.contains(value ?? 2) ? (value ?? 2) : 2 }
    enum Rest: String, Codable { case quiet, limit, interrupted }
    struct Question: Codable, Equatable {
        var from: String
        var to: String
        var question: String
        var invited = false
        var answered = false
        var answerRequest: String?
        var carried: Bool?
        var dismissed: Bool?
        var isOpen: Bool { !answered && dismissed != true }
    }
    struct FirstRound: Codable, Equatable {
        let request: String
        let targets: [String]
        var started: Set<String> = []
        var finished: Set<String> = []
        var settled = false
    }
    struct Invitation: Codable, Equatable {
        let from: String
        let to: String
        let question: String?
        /// The reply whose @ (or question) made this invitation, so an invitation that can't
        /// be delivered is shown on that reply (focused-update-1).
        var source: UUID? = nil
    }
    let roomID: UUID
    let messageID: String
    private(set) var seats: [String]
    /// Room members who join this message only when a reply names them with @ (the asker's
    /// follow-up to a stripe answer). Never Jason's chips, never anyone outside the room.
    private(set) var guests: [String]? = nil
    private(set) var allowance: Int
    private(set) var used = 0
    private(set) var replies = 0
    private(set) var invitations: [Invitation]?
    private(set) var first: [String]
    private(set) var requests: [String: String] = [:]
    private(set) var firstRound: FirstRound?
    private var recoveredFirstRequests: Set<String>?
    var grokSmallerCopies: Bool?
    private(set) var finished: Set<String> = []
    private(set) var questions: [Question] = []
    private(set) var heldAsks: [UUID] = []
    private(set) var failed: Set<String> = []
    private(set) var stopped = false
    private(set) var rest: Rest?

    init(roomID: UUID, messageID: String, seats: [String], rounds: Int, firstTurns: [String]? = nil, guests: [String] = []) {
        self.roomID = roomID; self.messageID = messageID
        var unique: Set<String> = []
        self.seats = (firstTurns ?? seats).filter { seats.contains($0) && unique.insert($0).inserted }
        let roster = self.seats
        first = (firstTurns ?? roster).filter { roster.contains($0) }
        let invited = guests.filter { !roster.contains($0) && unique.insert($0).inserted }
        if !invited.isEmpty { self.guests = invited }
        // Each member who may join gets the same share of follow-ups as a chosen recipient.
        allowance = Self.setting(rounds) * (self.seats.count + invited.count)
    }
    /// A member this message's replies may hand the floor to.
    func reachable(_ agent: String) -> Bool { seats.contains(agent) || guests?.contains(agent) == true }
    /// Everyone a reply may hand the floor to (chosen recipients first).
    var handoffRoster: [String] { seats + (guests ?? []) }
    /// Invitations that will now never be served (the rounds rested or ended). Taken once.
    mutating func takeUndelivered() -> [Invitation] {
        guard rest != nil || stopped else { return [] }
        let pending = invitations ?? []
        invitations = nil
        return pending
    }
    /// Jason's one-click send to a member an @ didn't reach: counted as one more turn of this
    /// message (never against the allowance), and that reply's own @s are followed as usual.
    mutating func reserveManual(_ agent: String, request: String) {
        if !reachable(agent) { guests = (guests ?? []) + [agent] }
        requests[request] = agent
        if stopped { stopped = false }
        rest = nil
        allowance = max(allowance, used + 1)
        used += 1
    }
    func owns(_ request: String) -> Bool { firstRound?.request == request || requests[request] != nil }
    /// Round 1 is reserved as ONE existing NativeRoom dispatch, with one shared
    /// request ID and an independently counted terminal reply for every target.
    mutating func beginFirstRound(_ request: String) {
        guard used == 0, firstRound == nil, requests.isEmpty else { return }
        used = seats.count; first = []
        firstRound = FirstRound(request: request, targets: seats)
    }
    mutating func settleFirstRound(_ request: String) {
        guard firstRound?.request == request else { return }
        if let initial = firstRound, !stopped {
            failed.formUnion(initial.targets.filter { !initial.finished.contains($0) })
        }
        firstRound?.settled = true
    }
    /// Older serial-round snapshots have no shared first-round record. On reopen
    /// the host conservatively scopes them to the original dispatch's recipients.
    mutating func restrict(to chosen: [String]) {
        seats = seats.filter(chosen.contains)
        first.removeAll { !seats.contains($0) }
        let guests = self.guests ?? [], kept = seats
        invitations?.removeAll { !kept.contains($0.to) && !guests.contains($0.to) }
    }
    var talking: Bool { !stopped && rest == nil }
    var hasOwedFirstTurns: Bool { firstRound != nil && !first.isEmpty && !stopped }
    func owesFirstTurn(to agent: String) -> Bool { hasOwedFirstTurns && first.contains(agent) }
    func isRecoveredFirstTurn(_ request: String) -> Bool { recoveredFirstRequests?.contains(request) == true }
    var restText: String? {
        switch rest {
        case .quiet: return "Everyone's had their say"
        case .limit: return "Round limit reached"
        case .interrupted: return "A reply didn't finish"
        case nil: return nil
        }
    }
    var unanswered: [Question] { questions.filter(\.isOpen) }
    func nextInvitation(to agent: String) -> Invitation? {
        invitations?.first { $0.to == agent }
    }
    /// Keep the original request as one dispatch. Handoffs wait until that
    /// dispatch and any preceding follow-up have both settled.
    mutating func candidate(roster: [String], connected: [String]) -> String? {
        guard !stopped, firstRound?.settled != false, requests.keys.allSatisfy(finished.contains) else { return nil }
        let available = roster.filter(connected.contains)
        if let initial = first.first(where: available.contains), talking || hasOwedFirstTurns { return initial }
        guard talking else { return nil }
        let queued = invitations ?? []
        if let next = queued.first(where: { available.contains($0.to) }) {
            if used < allowance { return next.to }
            rest = .limit
        } else {
            rest = !failed.isEmpty || queued.contains { roster.contains($0.to) } ? .interrupted : .quiet
        }
        return nil
    }
    @discardableResult mutating func reserve(_ agent: String, request: String) -> Bool {
        guard !stopped, firstRound?.settled != false, reachable(agent),
              !owns(request), requests.keys.allSatisfy(finished.contains) else { return false }
        if owesFirstTurn(to: agent) {
            first.removeAll { $0 == agent }
            recoveredFirstRequests = (recoveredFirstRequests ?? []).union([request])
            requests[request] = agent
            rest = nil
            return true
        }
        guard talking, used < allowance else { return false }
        if let firstIndex = first.firstIndex(of: agent) {
            first.remove(at: firstIndex)
        } else {
            guard let index = invitations?.firstIndex(where: { $0.to == agent }),
                  let next = invitations?.remove(at: index) else { return false }
            if let question = next.question,
               let questionIndex = questions.firstIndex(where: { $0.isOpen && $0.from == next.from && $0.to == agent && $0.question == question }) {
                questions[questionIndex].invited = true
                questions[questionIndex].answerRequest = request
            }
        }
        // Reservation starts one budgeted turn. Failed saves or dispatches never replay it.
        used += 1
        requests[request] = agent
        return true
    }
    mutating func started(_ request: String, agent supplied: String? = nil) {
        guard !stopped, let agent = supplied, seats.contains(agent) else { return }
        let initial = firstRound?.request == request && firstRound?.finished.contains(agent) == false
        guard initial || (isRecoveredFirstTurn(request) && requests[request] == agent && !finished.contains(request)) else { return }
        firstRound?.started.insert(agent)
    }
    mutating func finish(_ request: String, agent supplied: String? = nil, status: String, pass: Bool, content: Bool,
                         ask: TeammateAsk?, handoffs: [String] = [], missedFirstTurn: Bool = false, source: UUID? = nil) {
        guard let agent = supplied ?? requests[request], reachable(agent) else { return }
        let initial = firstRound?.request == request
        guard initial || requests[request] == agent else { return }
        let key = initial ? request + "/" + agent : request
        guard finished.insert(key).inserted else { return }
        if initial { firstRound?.finished.insert(agent) }
        if status == "completed" { replies += 1 }
        guard !stopped else { return }
        guard status == "completed" else {
            failed.insert(agent)
            if missedFirstTurn, (initial || isRecoveredFirstTurn(request)),
               firstRound?.started.contains(agent) == false, !first.contains(agent) { first.append(agent) }
            return
        }
        if !pass && content { answerAssignedReply(request, from: agent) }
        if !pass { enqueue(from: agent, ask: ask, handoffs: handoffs, source: source) }
    }
    private mutating func enqueue(from agent: String, ask: TeammateAsk?, handoffs: [String], source: UUID?) {
        var targets = handoffs
        var question: TeammateAsk?
        if let ask, reachable(ask.to), ask.to != agent {
            let existing = questions.first { $0.isOpen && $0.from == agent && $0.to == ask.to && $0.question == ask.question }
            if existing?.carried != true {
                if existing == nil { questions.append(Question(from: agent, to: ask.to, question: ask.question)) }
                question = ask
                targets.append(ask.to)
            }
        }
        var seen: Set<String> = []
        for target in targets where target != agent && reachable(target) && seen.insert(target).inserted {
            if invitations == nil { invitations = [] }
            invitations?.append(Invitation(from: agent, to: target, question: question?.to == target ? question?.question : nil, source: source))
        }
    }
    /// An explicit acknowledgement can resolve a carried display record without
    /// creating an invitation or treating an unrelated reply as an answer.
    mutating func answerQuestion(from agent: String, reference: TeammateAsk) {
        for index in questions.indices where questions[index].isOpen && questions[index].to == agent &&
            questions[index].from == reference.to && questions[index].question == reference.question {
            questions[index].answered = true; questions[index].invited = true; questions[index].answerRequest = nil
        }
        invitations?.removeAll { $0.to == agent && $0.from == reference.to && $0.question == reference.question }
    }
    mutating func answerAssignedReply(_ request: String, from agent: String) {
        for index in questions.indices where questions[index].isOpen && questions[index].to == agent &&
            questions[index].answerRequest == request {
            questions[index].answered = true; questions[index].invited = true; questions[index].answerRequest = nil
        }
    }
    mutating func dismissQuestion(_ index: Int) {
        guard questions.indices.contains(index) else { return }
        let question = questions[index]
        invitations?.removeAll { $0.to == question.to && $0.from == question.from && $0.question == question.question }
        questions[index].dismissed = true; questions[index].invited = true; questions[index].answerRequest = nil
    }
    mutating func inheritQuestions(from previous: ConversationRounds?) {
        guard let previous else { return }
        heldAsks = previous.heldAsks
        // The rest-line ledger survives any number of messages and roster choices.
        // Invitation state never does: carried questions cannot summon an agent.
        var seen: Set<[String]> = []
        questions = previous.unanswered.filter { seen.insert([$0.from, $0.to, $0.question]).inserted }.map {
            var q = $0; q.carried = true; q.invited = true; return q
        }
    }
    mutating func hold(_ id: UUID) { if !heldAsks.contains(id) { heldAsks.append(id) } }
    mutating func end() {
        guard talking || hasOwedFirstTurns else { return }
        stopped = true; first = []; invitations = nil; rest = .interrupted
        finished.formUnion(requests.keys)
        if let initial = firstRound {
            finished.formUnion(initial.targets.map { initial.request + "/" + $0 })
            firstRound?.settled = true
        }
        for index in questions.indices where !questions[index].answered {
            questions[index].invited = true
        }
    }
    /// Jason's Pass is its own bounded continuation (relay limit, Stop, "Pass finished").
    /// Conversation rounds stand down for that message so the two never compete for
    /// turns. No rest line appears; carried questions stay for the next message.
    mutating func yieldToPass() {
        guard !stopped else { return }
        stopped = true; first = []; invitations = nil
        finished.formUnion(requests.keys)
        if let initial = firstRound {
            finished.formUnion(initial.targets.map { initial.request + "/" + $0 })
            firstRound?.settled = true
        }
    }
    /// Restart retains evidence and counters, but drops all pending invitations.
    mutating func reopened() { end() }

}

struct TeammateAsk: Equatable { let to: String; let question: String }

enum TeammateAsks {
    static let marker = "<<ASK_TEAMMATE "
    static let answerMarker = "<<ANSWER_TEAMMATE "
    static var howTo: String { """
    After the first round, follow-up turns require a handoff or a direct teammate question. To answer a teammate's point or invite a comment, write @Name using their display name in your own reply. Use only teammates invited to \(UserIdentity.possessive()) current message. Names without @, quoted text, code and pasted history do not hand off the floor. Do not tag yourself. The room stops when nobody hands off or the shared reply allowance is spent. If you have nothing useful to add, reply exactly PASS.
    For an explicit question you can also emit one <<ASK_TEAMMATE {"to":"codex","question":"one short question"}>> line using their seat ID. Tagging and asking the same teammate in one reply gives them one follow-up. These invitations wait until the first round settles.
    If you answer an ASK_TEAMMATE question, acknowledge it even in your first-round reply. Include <<ANSWER_TEAMMATE {"to":"claude","question":"exact original question"}>> alongside your answer. Use the asker's seat ID for "to" and copy the question exactly. This clears the pending invitation. Use @Name only if you also want to invite a new response.
    """ }
    struct Extracted { let text: String; let ask: TeammateAsk? }
    static func visibleText(_ reply: String, streaming: Bool) -> String {
        var text = extract(extract(reply, roster: []).text, roster: [], marker: answerMarker).text
        if streaming {
            for marker in [marker, answerMarker] {
                if let start = text.range(of: marker) { text = String(text[..<start.lowerBound]) }
                for length in stride(from: marker.count - 1, through: 2, by: -1) where text.hasSuffix(marker.prefix(length)) {
                    text.removeLast(length); break
                }
            }
        }
        return text
    }
    /// Balanced JSON scanning preserves question strings containing braces or >>.
    /// All complete markers are stripped; at most one valid request per reply acts.
    static func extract(_ reply: String, roster: [String], marker: String = TeammateAsks.marker, ownProseOnly: Bool = false) -> Extracted {
        var output = "", cursor = reply.startIndex, ask: TeammateAsk?
        while let range = reply.range(of: marker, range: cursor..<reply.endIndex) {
            output += reply[cursor..<range.lowerBound]
            var index = range.upperBound
            while index < reply.endIndex && reply[index].isWhitespace { index = reply.index(after: index) }
            let start = index
            guard index < reply.endIndex, reply[index] == "{" else { output += marker; cursor = index; continue }
            var depth = 0, quoted = false, escaped = false
            repeat {
                let c = reply[index]
                if quoted { if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { quoted = false } }
                else if c == "\"" { quoted = true }
                else if c == "{" { depth += 1 }
                else if c == "}" { depth -= 1 }
                index = reply.index(after: index)
            } while index < reply.endIndex && depth > 0
            let end = index
            while index < reply.endIndex && reply[index].isWhitespace { index = reply.index(after: index) }
            guard depth == 0, reply[index...].hasPrefix(">>") else { output += reply[range.lowerBound..<end]; cursor = end; continue }
            if ask == nil, (!ownProseOnly || TeammateTags.isOwnProse(at: range.lowerBound, in: reply)), let data = String(reply[start..<end]).data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let target = object["to"] as? String, let question = object["question"] as? String {
                let to = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let text = question.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
                if roster.contains(to), !text.isEmpty, text.utf16.count <= 1000 { ask = TeammateAsk(to: to, question: text) }
            }
            cursor = reply.index(index, offsetBy: 2)
        }
        output += reply[cursor...]
        return Extracted(text: output.trimmingCharacters(in: .whitespacesAndNewlines), ask: ask)
    }
}
