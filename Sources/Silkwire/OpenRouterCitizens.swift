import Foundation

// OpenRouter teammates are full teammates (Jason, Dec 6): same rooms, look and place as everyone
// else, and they can be added to shared rooms. They differ only in what they may do: text in,
// plus pictures when OpenRouter's models list says their model takes them (openrouter-images-1),
// and text out. Only the shared-room host can act on a tool marker under current grants.

/// The library's OpenRouter teammates, app-wide like GrokSeat and RemoteOpenClawCatalog, so the
/// shared `names` and `roomAgents` lists include them. The store activates it from preferences.
enum OpenRouterSeats {
    private static let lock = NSLock()
    private static var seats: [OpenRouterSeat] = []
    static var all: [OpenRouterSeat] { lock.lock(); defer { lock.unlock() }; return seats }
    static var agents: [String] { all.map(\.agent) }
    static var names: [String: String] { Dictionary(all.map { ($0.agent, $0.name) }) { first, _ in first } }
    static func seat(_ agent: String?) -> OpenRouterSeat? { all.first { $0.agent == agent } }
    static func activate(_ value: [OpenRouterSeat]?) { lock.lock(); seats = value ?? []; lock.unlock() }
}

/// One OpenRouter teammate's seat in one shared room. The seat belongs to the teammate (its own
/// ID), never to the model: two teammates on the same model are two members.
struct OpenRouterRoomMember: Codable, Equatable {
    enum Sharing: String, Codable, CaseIterable {
        /// The exact recent room messages the add sheet counted, by ID (the default).
        case recentHistory
        /// Only messages written after they were added.
        case fromNow
    }
    var agent: String
    var sharing: Sharing
    /// For display only ("Sees recent history from …"): the time of the oldest approved message,
    /// or the moment they were added. Never used to choose what is sent.
    var cutoff: Date
    var addedAt: Date
    /// The exact earlier messages Jason approved on the add sheet (Recent history), by ID.
    /// Empty for "Only messages from now on".
    var approved: [UUID]?
    /// The join point: the ID of every message already in the room when they joined. A message
    /// in this set is from before they joined and is sent to them only if its ID is also in
    /// `approved`; every other message came after and is shared as usual. IDs, not times or
    /// positions: replies can be moved to the end of the room when their first words arrive
    /// (TranscriptFlow.placeFirstWords), and two messages can share a timestamp. Nil (a member
    /// saved without a join point): nothing from the room is sent to them.
    var earlier: [UUID]?
}

/// What an OpenRouter teammate may be sent from a room (pure, testable).
@MainActor enum OpenRouterRoomShare {
    /// "Recent history" covers at most this many messages and characters, newest first.
    static let recentMessages = 40
    static let recentCharacters = 24_000
    /// A room message that may be shared: the person's delivered words and teammates' finished
    /// replies. Silkwire notices, Builder receipts, background results, passes, unfinished or
    /// failed messages and messages without a date are never shared. Attachments never travel
    /// from history: a picture goes only with the message it is on (openrouter-images-1).
    static func shareable(_ message: Message) -> Bool {
        guard message.createdAt != nil, !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if message.author == ReplyScroll.userAuthor { return ["sent", "completed"].contains(message.state) }
        guard TeammateAuthors.agent(for: message.author) != nil else { return false }
        return message.state == "completed" && !ConversationStore.isPass(message.text) && message.detail != "Passed"
    }
    /// The exact messages "Recent history" offers if Jason confirmed now: the newest shareable
    /// messages within the limits, by ID in room order, and the time of the oldest (for the
    /// sheet's wording). With nothing to share both are empty.
    struct Recent: Equatable {
        var ids: [UUID]
        var oldest: Date?
        var count: Int { ids.count }
    }
    static func recent(_ messages: [Message]) -> Recent {
        var used = 0, picked: [Message] = []
        for message in messages.reversed() where shareable(message) {
            let size = message.text.utf16.count
            guard picked.count < recentMessages, used + size <= recentCharacters else { break }
            used += size; picked.append(message)
        }
        return Recent(ids: picked.reversed().map(\.id), oldest: picked.last?.createdAt)
    }
    /// The room messages this member may see, in room order: messages that came after the join
    /// point, and from before it only the ones Jason approved by ID. No timestamps are compared.
    static func visible(_ messages: [Message], for member: OpenRouterRoomMember) -> [Message] {
        guard let earlier = member.earlier else { return [] }
        let before = Set(earlier), approved = Set(member.approved ?? [])
        return messages.filter { shareable($0) && (!before.contains($0.id) || approved.contains($0.id)) }
    }
    /// The same, as chat lines: this teammate's own replies as "assistant", everyone else's words
    /// as "user" lines that name who said them. Display text only (no hidden markers).
    static func lines(_ messages: [Message], for member: OpenRouterRoomMember, agent: String) -> [OpenRouterClient.ChatLine] {
        let own = names[agent]
        return visible(messages, for: member).filter { !ReplyTidy.leavesNothing($0) }.map { message in
            var message = message; message.text = ReplyTidy.historyText(message)
            if message.replyDetails == nil { message.replyDetails = ReplyDetails() } else { message.replyDetails?.fragments = [] }
            return message.author == own || message.author == agent
                ? .init(role: "assistant", content: message.forDisplay.text)
                : .init(role: "user", content: TeammateAuthors.promptLabel(message.author) + ": " + message.forDisplay.text)
        }
    }
}

/// One shared-room turn for an OpenRouter teammate: the system line, the Project brief and the
/// room rules, then the room messages this teammate may see (newest kept within the budget),
/// then the message being answered and, if granted, this reply’s own host tool results.
/// Pictures on the message being answered travel beside these lines (the transport's
/// `attachments`), never inside them.
enum OpenRouterTurn {
    static let budget = 48_000
    /// The room hands the transport these lines as one framed text.
    static let frame = "SILKWIRE-OPENROUTER-TURN\n"
    static let textOnly = "TEXT ONLY: In Silkwire you can only write text. You have no tools, files, memory, web access or computer control here, and Silkwire never acts on markers or @mentions in your reply; it shows them as written."
    static func systemLine(_ seat: OpenRouterSeat) -> String {
        "You are a teammate in a Silkwire room, \(TeammateIdentity.pointer).\n" + TeammateIdentity.line(seat: seat.agent, name: seat.name) + "\nYour job: \(seat.job)\n" + SlimBrief.conversationGuidance
    }
    static func briefLine(_ brief: String) -> String? {
        let text = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : "PROJECT BRIEF:\n" + text
    }
    /// `tools`: the seat's tool text when any of its switches is on (tools-for-every-seat-1);
    /// nil keeps the text-only line, exactly as before.
    static func rulesLine(_ rules: String, tools: String? = nil) -> String { "ROOM RULES:\n" + rules + "\n" + (tools ?? textOnly) }
    /// `tail`: this reply's own tool steps so far (its marker reply, then Silkwire's quoted
    /// result), after the message. Always kept; the room bounds it (`tailBudget`).
    static func lines(seat: OpenRouterSeat, brief: String, rules: String, history: [OpenRouterClient.ChatLine],
                      replies: [OpenRouterClient.ChatLine], input: OpenRouterClient.ChatLine, budget: Int = budget,
                      tools: String? = nil, tail: [OpenRouterClient.ChatLine] = []) -> [OpenRouterClient.ChatLine] {
        let fixed = [OpenRouterClient.ChatLine(role: "system", content: systemLine(seat))]
            + (briefLine(brief).map { [OpenRouterClient.ChatLine(role: "system", content: $0)] } ?? [])
            + [OpenRouterClient.ChatLine(role: "system", content: rulesLine(rules, tools: tools))]
        var left = budget - (fixed + [input] + tail).reduce(0) { $0 + $1.content.utf16.count }
        var kept: [OpenRouterClient.ChatLine] = []
        for line in (history + replies).reversed() {
            let size = line.content.utf16.count
            guard size <= left else { break }
            left -= size; kept.insert(line, at: 0)
        }
        return fixed + kept + [input] + tail
    }
    /// One tool step's result in an OpenRouter turn, and every step's together.
    static let resultBudget = 12_000
    static let tailBudget = 28_000
    /// Keeps the newest whole steps (marker reply + result) within `tailBudget`, with a note
    /// where older steps were left out. Pairs stay together.
    static func boundedTail(_ steps: [OpenRouterClient.ChatLine]) -> [OpenRouterClient.ChatLine] {
        var kept: [OpenRouterClient.ChatLine] = [], used = 0, index = steps.count
        while index >= 2 {
            let pair = Array(steps[(index - 2)..<index]), size = pair.reduce(0) { $0 + $1.content.utf16.count }
            guard used + size <= tailBudget else { break }
            kept.insert(contentsOf: pair, at: 0); used += size; index -= 2
        }
        if index > 0 { kept.insert(.init(role: "user", content: "[Silkwire left out \(index / 2) earlier tool step(s) of this reply to fit. Their results are not repeated.]"), at: 0) }
        return kept
    }
    static func encode(_ lines: [OpenRouterClient.ChatLine]) -> String {
        frame + ((try? JSONEncoder().encode(lines)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]")
    }
    /// The same turn again, carrying a tool result Silkwire ran for this reply. The transport
    /// sends it only after this request's previous send was answered (never as a resend).
    static let continuationFrame = "SILKWIRE-OPENROUTER-CONTINUE\n"
    struct Continuation: Codable {
        let lines: [OpenRouterClient.ChatLine]
        let inputIndex: Int
    }
    static func encodeContinuation(_ lines: [OpenRouterClient.ChatLine], inputIndex: Int) -> String {
        let continuation = Continuation(lines: lines, inputIndex: inputIndex)
        return continuationFrame + ((try? JSONEncoder().encode(continuation)).flatMap { String(data: $0, encoding: .utf8) } ?? "")
    }
    /// A turn the room refuses before anything is sent (a text file), with its reason.
    static let refusalFrame = "SILKWIRE-OPENROUTER-REFUSED\n"
    static let attachmentRefusal = "OpenRouter teammates take text and pictures, not files. Nothing was sent to them; send the message again without the file."
    /// The one-on-one composer's notice for the same thing.
    static let fileRefusalNotice = "OpenRouter teammates take text and pictures, not files. Remove the file to send."
    static func refusal(_ text: String) -> String? { text.hasPrefix(refusalFrame) ? String(text.dropFirst(refusalFrame.count)) : nil }
    static func decode(_ text: String) -> [OpenRouterClient.ChatLine]? {
        guard text.hasPrefix(frame) else { return nil }
        return try? JSONDecoder().decode([OpenRouterClient.ChatLine].self, from: Data(text.dropFirst(frame.count).utf8))
    }
    static func decodeContinuation(_ text: String) -> Continuation? {
        guard text.hasPrefix(continuationFrame) else { return nil }
        return try? JSONDecoder().decode(Continuation.self, from: Data(text.dropFirst(continuationFrame.count).utf8))
    }
    /// The framed text may carry JSON escapes; the content budget above is what limits it.
    static let framedCap = 400_000
}

/// An OpenRouter teammate in a shared room. Each request is sent once. A host tool result
/// can continue the same reply only after its preceding request successfully answered.
@MainActor final class OpenRouterRoomTransport: NativeAgentTransport {
    struct Host {
        var seat: (String) -> OpenRouterSeat?
        /// Still a member of this room right now (removal before sending sends nothing).
        var admitted: (String, UUID) -> Bool
        var client: () -> OpenRouterClient?
        /// One request per teammate at a time, across every room and the one-on-one.
        var claim: (String, UUID) -> Bool
        var release: (String) -> Void
        var receipt: (UUID, String, String, OpenRouterReceipt) -> Void
        /// Can this teammate's model see pictures? Read from OpenRouter's models list.
        var pictures: (OpenRouterSeat) async -> OpenRouterPictures = { _ in .unchecked }
    }
    var eventHandler: ((NativeAgentEvent) -> Void)?
    private(set) var identity: ProviderIdentity?
    let agent: String
    let room: UUID
    private let host: Host
    /// Every request ID this seat has sent. A repeat is refused before anything leaves.
    private var sent: Set<String> = []
    /// Requests whose last send was answered (completed). Each lets exactly one continuation
    /// (a tool result for that same reply) go; an unanswered or failed send never does.
    private var answered: Set<String> = []
    private var running: (request: String, task: Task<Void, Never>)?
    private var stopped = false
    /// The room's last look at a continuation as its request leaves, after any wait here: the turn
    /// rebuilt without what may no longer be sent, or nil when nothing changed.
    var lastLook: (() -> String?)?
    /// How often a turn waiting for the teammate's other request checks again.
    var lineCheck: Duration = .milliseconds(100)
    var requiresFreshTurnContext: Bool { true }
    init(agent: String, room: UUID, host: Host) { self.agent = agent; self.room = room; self.host = host }

    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        guard let seat = host.seat(agent) else { throw nativeFailure("This OpenRouter teammate is no longer in Teammates.") }
        let value = ProviderIdentity(id: seat.agent, started: false, model: seat.model)
        self.identity = value; stopped = false
        return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        // Every refusal below happens before anything leaves this Mac.
        if let refused = OpenRouterTurn.refusal(text) { throw nativeInputRefusal(refused) }
        // Pictures only, on their own path beside the turn's text; files are refused.
        guard attachments.allSatisfy(\.isImage) else { throw nativeInputRefusal(OpenRouterTurn.attachmentRefusal) }
        let continuation = OpenRouterTurn.decodeContinuation(text)
        if continuation != nil {
            guard answered.contains(requestID) else { throw nativeInputRefusal("This reply's last request wasn't answered, so its tool result can't follow. Nothing was sent.") }
        } else {
            guard !sent.contains(requestID) else { throw nativeInputRefusal("Already sent once. Nothing was resent.") }
        }
        guard let lines = continuation?.lines ?? OpenRouterTurn.decode(text) else { throw nativeInputRefusal("Silkwire couldn't prepare this turn. Nothing was sent.") }
        stopped = false
        // One request per teammate at a time: wait for their other reply, then go.
        while !host.claim(agent, room) {
            if stopped || Task.isCancelled { throw nativeInputRefusal("Stopped before sending. Nothing was sent.") }
            guard host.admitted(agent, room) else { throw nativeInputRefusal(Self.removedNote(agent)) }
            try? await Task.sleep(for: lineCheck)
        }
        var claimed = true
        defer { if claimed { host.release(agent) } }
        guard !stopped, !Task.isCancelled else { throw nativeInputRefusal("Stopped before sending. Nothing was sent.") }
        guard host.admitted(agent, room) else { throw nativeInputRefusal(Self.removedNote(agent)) }
        guard let seat = host.seat(agent), let client = host.client() else { throw nativeInputRefusal("This OpenRouter teammate is no longer in Teammates. Nothing was sent.") }
        guard OpenRouterModel.directChat(seat.model) else { throw nativeInputRefusal("Choose a direct text chat model in Teammates. Nothing was sent.") }
        // The model's input types decide whether the pictures go; the text goes either way.
        var images: [Attachment] = [], leftOut: String?
        if !attachments.isEmpty {
            let support = await host.pictures(seat)
            if support == .accepted { images = attachments } else { leftOut = OpenRouterCitizen.picturesLeftOut(name: seat.name, support) }
            // That check may have waited on OpenRouter's list: look again before anything leaves.
            guard !stopped, !Task.isCancelled else { throw nativeInputRefusal("Stopped before sending. Nothing was sent.") }
            guard host.admitted(agent, room) else { throw nativeInputRefusal(Self.removedNote(agent)) }
            guard host.seat(agent)?.model == seat.model else { throw nativeInputRefusal("\(seat.name)'s model changed before sending. Nothing was sent.") }
        }
        // Claim and the model lookup can suspend. Consume permission to send only once.
        if continuation != nil {
            guard answered.contains(requestID) else { throw nativeInputRefusal("This reply's last request wasn't answered, so its tool result can't follow. Nothing was sent.") }
        } else {
            guard !sent.contains(requestID) else { throw nativeInputRefusal("Already sent once. Nothing was resent.") }
        }
        if case .failure(.notSent(let reason)) = OpenRouterClient.pictureCopies(images) { throw nativeInputRefusal(reason) }
        let key: String
        do { key = try client.readSecret(seat.id) } catch { throw nativeInputRefusal(OpenRouterClient.problem(error) + " Nothing was sent.") }
        guard !key.isEmpty, !lines.contains(where: { $0.content.contains(key) }) else { throw nativeInputRefusal("Remove the OpenRouter key from the room or job. Nothing was sent.") }
        sent.insert(requestID); answered.remove(requestID)
        claimed = false
        let room = self.room, agent = self.agent, host = self.host
        let lastLook = continuation == nil ? nil : self.lastLook
        let task = Task { @MainActor [weak self] in
            let now = lastLook?().flatMap(OpenRouterTurn.decodeContinuation)
            let lines = now?.lines ?? lines, inputIndex = now?.inputIndex ?? continuation?.inputIndex
            let outcome: Result<OpenRouterClient.ChatReply, OpenRouterClient.ChatFailure>
            do { outcome = .success(try await client.chat(model: seat.model, messages: lines, images: images, imageLine: inputIndex, key: key)) }
            catch { outcome = .failure(error as? OpenRouterClient.ChatFailure ?? OpenRouterClient.transportFailure(error)) }
            host.release(agent)
            guard let self, self.running?.request == requestID else { return }
            self.running = nil
            let emit: (NativeAgentEvent) -> Void = { self.eventHandler?(.attributed(requestID: requestID, $0)) }
            if self.stopped {
                emit(.finished(status: "interrupted", message: "Stopped. OpenRouter may have received this message; nothing was resent."))
                return
            }
            switch outcome {
            case .success(let reply):
                self.answered.insert(requestID)
                host.receipt(room, requestID, agent, reply.receipt)
                emit(.replace(reply.text))
                let notes = [leftOut, reply.finishReason == "length" ? "The reply stopped at the model's length limit." : nil].compactMap { $0 }
                emit(.finished(status: "completed", message: notes.isEmpty ? nil : notes.joined(separator: " ")))
            case .failure(.notSent(let why)):
                emit(.finished(status: "failed", message: why + " Nothing was resent."))
            case .failure(.unconfirmed(let why)):
                emit(.finished(status: "unconfirmed", message: "Delivery not confirmed. " + why + " Nothing was resent."))
            }
        }
        running = (requestID, task)
    }
    static func removedNote(_ agent: String) -> String {
        "\(names[agent] ?? "This teammate") was removed from this room before this was sent. Nothing was sent."
    }
    func stop() async throws {
        stopped = true
        // Ends the wait; a request already sent may have arrived, and is never sent again.
        running?.task.cancel()
    }
    func stopPrevious() async throws { try await stop() }
    func close() { stopped = true; running?.task.cancel(); running = nil }
    func connectionDetail() async throws -> ConnectionDetail {
        let seat = host.seat(agent)
        return ConnectionDetail(agent: agent, installed: seat != nil, signedIn: seat != nil, account: "OpenRouter · pay per use",
                                model: seat?.model ?? "", effort: "", speed: "", permissions: OpenRouterCitizen.permissions, usage: [], models: [])
    }
}

/// Plain words used wherever an OpenRouter teammate is shown.
enum OpenRouterCitizen {
    static let textOnly = "Text only"
    static let textAndPictures = "Text and pictures"
    static let picturesUnchecked = "Text · pictures not checked"
    static let permissions = "Text only. No files, memory, web, computer control or tools; markers in replies are shown as text."
    static let limits = "No files, memory, web, computer control or tools; markers in replies are shown as text."
    /// The short label for what this teammate can receive (was always "Text only").
    static func receives(_ seat: OpenRouterSeat) -> String {
        switch seat.pictures { case .accepted: textAndPictures; case .refused: textOnly; case .unchecked: picturesUnchecked }
    }
    static func oneOnOneReceives(_ seat: OpenRouterSeat) -> String {
        receives(seat) + " · tools in shared rooms only"
    }
    /// The longer line explains what the model can receive and how that was learned.
    static func receivesDetail(_ seat: OpenRouterSeat) -> String {
        let what: String
        switch seat.pictures {
        case .accepted:
            what = "Receives text and pictures. OpenRouter's models list says \(seat.model) takes images, so pictures on a message you send \(seat.name) go with it, up to 6 per message and 2 MB each. Earlier pictures in a room are never sent later."
        case .refused:
            what = "Receives text only. OpenRouter's models list says \(seat.model) can't take images, so pictures you send \(seat.name) are left out and the message says so."
        case .unchecked:
            what = "Receives text. Whether \(seat.model) can see pictures isn't checked yet; Silkwire reads OpenRouter's models list the first time you send \(seat.name) a picture, or when you press Check."
        }
        return what
    }
    /// The note on a reply whose pictures were left out.
    static func picturesLeftOut(name: String, _ support: OpenRouterPictures) -> String {
        support == .refused ? "\(name)'s model can't see pictures; \(name) got the text."
            : "Silkwire couldn't check whether \(name)'s model can see pictures, so it didn't send them; \(name) got the text."
    }
    /// What the add sheet says about each choice.
    static func sharingTitle(_ sharing: OpenRouterRoomMember.Sharing) -> String {
        sharing == .recentHistory ? "Recent history" : "Only messages from now on"
    }
    static func cutoffLabel(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .standard) }
    static func sees(_ member: OpenRouterRoomMember) -> String {
        member.sharing == .fromNow ? "Sees messages from " + cutoffLabel(member.cutoff) + " on (added then)."
            : "Sees recent history from " + cutoffLabel(member.cutoff) + " on."
    }
    static func disclosure(name: String) -> String {
        "The room's text is sent to OpenRouter and to the company hosting \(name)'s model. Nothing is shared until you confirm."
    }
    enum KeyStatus: Equatable { case checked, missing, couldNotCheck
        var label: String { switch self { case .checked: "Key checked"; case .missing: "Key missing"; case .couldNotCheck: "Couldn't check" } }
    }
}

extension ConversationStore {
    /// The factory the room uses: OpenRouter teammates get the text-only transport; everyone
    /// else gets the provider transport they always had.
    func roomFactory(_ base: NativeRoom.Factory?) -> NativeRoom.Factory? {
        guard let base else { return nil }
        return { [weak self] agent, room in
            guard OpenRouterSeat.owns(agent), let self, let id = UUID(uuidString: room) else { return base(agent, room) }
            return OpenRouterRoomTransport(agent: agent, room: id, host: self.openRouterHost)
        }
    }
    var openRouterHost: OpenRouterRoomTransport.Host {
        OpenRouterRoomTransport.Host(
            seat: { [weak self] agent in self?.openRouterSeat(agent) },
            admitted: { [weak self] agent, room in self?.savedConversation(room)?.openRouterMembers?.contains { $0.agent == agent } == true },
            client: { [weak self] in self?.openRouter },
            claim: { [weak self] agent, room in
                guard let self, self.openRouterBusy[agent] == nil else { return false }
                self.openRouterBusy[agent] = room; return true
            },
            release: { [weak self] agent in self?.openRouterBusy[agent] = nil },
            receipt: { [weak self] room, request, agent, receipt in
                guard let self else { return }
                self.updateConversation(room) { room in
                    guard let i = room.messages.lastIndex(where: { $0.requestId == request && $0.author == names[agent] }) else { return }
                    // A reply that used tools made several requests: its receipt is their total.
                    room.messages[i].openRouterReceipt = room.messages[i].openRouterReceipt.map { $0.adding(receipt) } ?? receipt
                    if let model = receipt.model { room.messages[i].replyModel = model }
                }
            },
            pictures: { [weak self] seat in await self?.openRouterPictures(seat) ?? .unchecked })
    }

    /// This room's OpenRouter members (shared rooms only).
    func openRouterMembers(in id: UUID) -> [OpenRouterRoomMember] { savedConversation(id)?.openRouterMembers ?? [] }

    /// OpenRouter teammates who could be added to the open room: every saved one not in it.
    func addableOpenRouterTeammates(in id: UUID) -> [String] {
        guard let room = savedConversation(id), room.focusedAgent == nil, !room.archived else { return [] }
        let inside = Set((room.openRouterMembers ?? []).map(\.agent))
        return (preferences.openRouterSeats ?? []).map(\.agent).filter { !inside.contains($0) }
    }

    /// Adds (with what they'll see) or removes an OpenRouter teammate in the open shared room.
    /// Only Jason's confirm calls this; nothing adds them by itself. Removing works at any time:
    /// a turn already waiting for them is refused before it leaves, and their one-on-one and
    /// place on the team are untouched.
    /// `approved` is the exact list of messages the add sheet counted for Recent history, so what
    /// Jason confirmed is exactly what is shared from before the join: never a message the sheet
    /// didn't count. Every message already in the room is recorded as the join point.
    func setOpenRouterRoomMember(_ agent: String, included: Bool, sharing: OpenRouterRoomMember.Sharing = .recentHistory, approved shown: [UUID]? = nil, now: Date = Date()) throws {
        guard storageError == nil, !conversation.archived, conversation.focusedAgent == nil,
              let seat = openRouterSeat(agent) else { throw nativeFailure("Add OpenRouter teammates in a shared room.") }
        let previous = conversation.openRouterMembers, previousRecipient = conversation.recipient, previousRemoved = conversation.removedRoomMembers
        var members = previous ?? []
        if included {
            guard !members.contains(where: { $0.agent == agent }) else { return }
            // Two seats with one name would be indistinguishable in the room.
            let taken = participants.filter { $0 != agent }.compactMap { names[$0]?.lowercased() }
            guard !taken.contains(seat.name.lowercased()) else { throw nativeFailure("Someone in this room is already called \(seat.name). Rename one of them in Teammates first.") }
            let earlier = conversation.messages.map(\.id)
            var approved: [UUID] = []
            if sharing == .recentHistory {
                // Only what the sheet counted that is still in the room and still shareable.
                let still = Set(conversation.messages.filter(OpenRouterRoomShare.shareable).map(\.id))
                approved = (shown ?? OpenRouterRoomShare.recent(conversation.messages).ids).filter { still.contains($0) }
            }
            let oldest = approved.first.flatMap { id in conversation.messages.first { $0.id == id }?.createdAt }
            members.append(OpenRouterRoomMember(agent: agent, sharing: sharing, cutoff: oldest ?? now, addedAt: now, approved: approved, earlier: earlier))
        } else {
            guard members.contains(where: { $0.agent == agent }) else { return }
            members.removeAll { $0.agent == agent }
            // Never leave a draft addressed to someone no longer in the room.
            if conversation.recipient != "team" {
                let kept = conversation.recipient.split(separator: ",").map(String.init).filter { $0 != agent }
                conversation.recipient = kept.isEmpty ? "team" : kept.joined(separator: ",")
            }
        }
        conversation.openRouterMembers = members.isEmpty ? nil : members
        conversation.recordRoomMembership(agent, included: included)
        guard save() else {
            conversation.openRouterMembers = previous; conversation.recipient = previousRecipient; conversation.removedRoomMembers = previousRemoved
            throw nativeFailure("Could not save room membership.")
        }
        if included { joinLiveRoom(agent) }
        // A live seat that is mid-turn stays until the room is idle; its next send is refused.
        else { _ = try? leaveLiveRoom(agent) }
        status = included ? "\(seat.name) added to this room. Invite them on a message to hear from them." : "\(seat.name) removed from this room. Their one-on-one is unchanged."
    }

    /// For each OpenRouter teammate a message goes to: the room messages they may see (before
    /// this message) and who wrote the message, for the room to build their turn.
    func openRouterContext(room id: UUID, targets: [String], request: String) -> [String: Any] {
        guard let room = savedConversation(id) else { return [:] }
        var out: [String: Any] = [:]
        let earlier = room.messages.filter { $0.requestId != request }
        let input = room.messages.first { $0.requestId == request && ($0.author == ReplyScroll.userAuthor || Self.isPassContinuation($0)) }
        for agent in targets where OpenRouterSeat.owns(agent) {
            guard let member = room.openRouterMembers?.first(where: { $0.agent == agent }) else { continue }
            let lines = OpenRouterRoomShare.lines(earlier, for: member, agent: agent)
            out[agent] = ["history": lines.map { ["role": $0.role, "content": $0.content] },
                          "inputLabel": input.map { TeammateAuthors.promptLabel($0.author) } ?? UserIdentity.prompt]
        }
        return out
    }

    /// Settings › Teammates: is this teammate's key in the Keychain? Read only; nothing is sent.
    func openRouterKeyStatus(_ agent: String) -> OpenRouterCitizen.KeyStatus {
        guard let seat = openRouterSeat(agent) else { return .missing }
        do { return try openRouter.readSecret(seat.id).isEmpty ? .missing : .checked }
        catch { return error.localizedDescription.hasPrefix("Enter this teammate") ? .missing : .couldNotCheck }
    }
    /// The rooms this teammate is in: their one-on-one and the shared rooms they were added to.
    func openRouterRooms(_ agent: String) -> [Conversation] {
        let all = conversations.map { $0.id == conversation.id ? conversation : $0 } + (conversations.contains { $0.id == conversation.id } ? [] : [conversation])
        return all.filter { !$0.archived && ($0.focusedAgent == agent || $0.openRouterMembers?.contains { $0.agent == agent } == true) }
    }
    /// The model OpenRouter reported for this teammate's latest reply, in any room.
    func openRouterLastReply(_ agent: String) -> String? {
        let name = names[agent]
        return openRouterRooms(agent).flatMap(\.messages).filter { ($0.author == agent || $0.author == name) && $0.state == "completed" }
            .max { ($0.finishedAt ?? $0.createdAt ?? .distantPast) < ($1.finishedAt ?? $1.createdAt ?? .distantPast) }?.openRouterReceipt?.model
    }

    /// The sidebar's Agents list: every saved OpenRouter teammate, in the order they were saved.
    /// A teammate with no room yet is still listed, so their menu can open or make their one-on-one.
    /// Someone already drawn from the Project's own participant list is not drawn again.
    func openRouterSidebarSeats(_ project: UUID) -> [OpenRouterSeat] {
        let shown = Set(projects.first { $0.id == project }?.participants ?? [])
        return (preferences.openRouterSeats ?? []).filter { !shown.contains($0.agent) }
    }
    /// Under their name in the sidebar: where they are, and what they can receive.
    func openRouterSidebarLines(_ agent: String, project: UUID) -> [String] {
        openRouterRooms(agent).filter { $0.projectID == project }.map { room in
            if room.focusedAgent == agent {
                let label = openRouterSeat(agent).map(OpenRouterCitizen.receives) ?? OpenRouterCitizen.textOnly
                return label + " in " + room.title
            }
            if guestToolSummary(agent) != nil { return room.title + " · " + guestBadge(agent) }
            return guestBadge(agent) + " in " + room.title
        }
    }

    /// Can this teammate's current model see pictures? What OpenRouter's models list said is
    /// kept on the seat; with nothing kept, the list is read now (a read only: no room content
    /// leaves) and the answer saved. If it can't be read, the answer is "unchecked" and the
    /// pictures stay home.
    func openRouterPictures(_ seat: OpenRouterSeat) async -> OpenRouterPictures {
        let current = openRouterSeat(seat.agent) ?? seat
        guard current.pictures == .unchecked else { return current.pictures }
        return (try? await checkOpenRouterInputs(current.agent)) ?? .unchecked
    }
    /// Reads OpenRouter's models list for this teammate's model and keeps its input types on
    /// the seat. Throws with a plain reason if the list can't be read or omits the model.
    @discardableResult func checkOpenRouterInputs(_ agent: String) async throws -> OpenRouterPictures {
        guard let seat = openRouterSeat(agent) else { throw nativeFailure("This OpenRouter teammate is no longer in Teammates.") }
        let key = try openRouter.readSecret(seat.id)
        guard let modalities = try await openRouter.modelInputs(model: seat.model, key: key) else {
            throw nativeFailure("OpenRouter's models list doesn't include \(seat.model) for this key, so Silkwire can't tell whether it takes pictures.")
        }
        return try saveOpenRouterInputs(seat, modalities: modalities).pictures
    }
}
