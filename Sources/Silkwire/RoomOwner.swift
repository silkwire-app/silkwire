import Foundation

// Stage 1 of docs/one-live-room-map.md: everything that belongs to one room's live
// session lives in one object owned by that room, keyed by conversation ID.
//
// Not wired into ConversationStore yet. The store keeps its own fields and its
// `canChangeConversation` guard. `RoomOwners` keeps the same one-live-room lock:
// work starts only in the on-screen room, and nobody leaves a room that is working.

/// One message on its way to the team, owned by the room it was sent in.
/// Mirrors ConversationStore's `Outgoing`, plus Stop bookkeeping that lets late
/// output from a stopped message be refused instead of written.
struct RoomOutgoing {
    var askID: UUID? = nil
    /// Still being written to disk; dispatched only once that write lands.
    var saving = true
    /// The room took it. From here on it is never restored to the composer or resent.
    var accepted = false
    /// The composer text and attachments it took from its own room.
    var draft: String?
    var attachments: [Attachment] = []
    /// Who it is addressed to, fixed from its own room's recipients at Send.
    var targets: [String] = []
    /// Teammates stopped while it was still being saved: it never goes to them.
    var excluded: Set<String> = []
    var firstTextMarked = false
    /// The room session it was reserved in. A save that lands after a reconnect never dispatches.
    var generation: UUID? = nil
    /// Jason stopped the whole message. Its replies are final; later output is refused.
    var stopped = false
    /// Teammates Jason stopped one by one on this message.
    var stoppedAgents: Set<String> = []
    /// Teammates whose reply to it has ended (the room sent `finished`).
    var finishedAgents: Set<String> = []
    func isStopped(for agent: String) -> Bool { stopped || stoppedAgents.contains(agent) || excluded.contains(agent) }
    func isLive(for agent: String) -> Bool { !stopped && !stoppedAgents.contains(agent) && !excluded.contains(agent) }
}

@MainActor final class RoomOwner {
    let conversationID: UUID
    /// The room's own session generation. Events from an older one are stale for
    /// this room only; they never touch, discard or close another room.
    private(set) var generation = UUID()
    var seats: [String: Seat]
    private(set) var outgoing: [String: RoomOutgoing] = [:]
    /// Requests are UUIDs, so their order is kept separately.
    private(set) var outgoingOrder: [String] = []
    var connecting = false
    /// This room's Builder run is going. Like `builderRunning` in the store, it holds
    /// the one-live-room lock: the room can't be left or closed until Builder ends.
    var builderRunning = false
    /// Builder already chimed for this room's turn, so the turn's own chime stays quiet.
    var builderChimed = false
    private(set) var stopping = false
    private(set) var stoppingAgents: Set<String> = []
    var trustedReceipts: [String: [String: Any]] = [:]
    var relayActive = false
    var relayUsed = 0
    var relayCounted: Set<String> = []
    var silentRequests: Set<String> = []
    /// The question this room's composer answers, restored with its own draft.
    var draftAskID: UUID?
    var status = ""
    /// Unflushed reply text, keyed by request and agent. Only this room's requests.
    private(set) var pendingDeltas: [String: String] = [:]
    /// Requests that are over in this room: settled, rejected, failed or reset.
    /// A late event for one is refused, never applied to a newer reply.
    private var retired: Set<String> = []
    private var retiredOrder: [String] = []
    static let retiredLimit = 512

    init(conversationID: UUID, agents roster: [String] = agents) {
        self.conversationID = conversationID
        seats = Dictionary(uniqueKeysWithValues: roster.map { ($0, Seat()) })
    }
    var busy: Bool { !outgoing.isEmpty }
    var working: Bool { busy || connecting || builderRunning }
    var activeRequest: String? { outgoingOrder.last }

    /// A new session for this room (connect or reconnect). Every event from the old
    /// session is stale from now on, and its unflushed text is dropped with it.
    @discardableResult func renew() -> UUID {
        generation = UUID(); pendingDeltas = [:]
        return generation
    }
    func isRetired(_ request: String) -> Bool { retired.contains(request) }
    @discardableResult func addOutgoing(_ request: String, _ value: RoomOutgoing) -> Bool {
        guard !request.isEmpty, outgoing[request] == nil, !retired.contains(request) else { return false }
        outgoing[request] = value; outgoingOrder.append(request)
        return true
    }
    func editOutgoing(_ request: String, _ change: (inout RoomOutgoing) -> Void) {
        guard var value = outgoing[request] else { return }
        change(&value); outgoing[request] = value
    }
    func removeOutgoing(_ request: String) {
        guard outgoing.removeValue(forKey: request) != nil else { return }
        outgoingOrder.removeAll { $0 == request }
        dropDeltas(request)
        retire(request)
        if outgoing.isEmpty { stopping = false; stoppingAgents = [] }
    }
    func clearOutgoing() {
        for request in outgoingOrder { retire(request) }
        outgoing = [:]; outgoingOrder = []; pendingDeltas = [:]
        stopping = false; stoppingAgents = []
    }
    func beginStopping() { stopping = true; relayActive = false }
    func beginStopping(_ agent: String) { stoppingAgents.insert(agent); relayActive = false }
    /// Whether this agent still has a live reply in this room.
    func isWorking(_ agent: String) -> Bool { outgoingOrder.contains { outgoing[$0]?.targets.contains(agent) == true && outgoing[$0]?.isLive(for: agent) == true } }
    /// A stopped teammate stays "stopping" until the room confirms its reply ended, so
    /// nothing new is sent to it while its transport may still be finishing the old one.
    func isStillStopping(_ agent: String) -> Bool {
        outgoingOrder.contains { request in
            guard let value = outgoing[request], value.targets.contains(agent) else { return false }
            return value.isStopped(for: agent) && !value.finishedAgents.contains(agent) && !value.excluded.contains(agent)
        }
    }
    func refreshStoppingAgents() { stoppingAgents = stoppingAgents.filter(isStillStopping) }

    static func deltaKey(_ request: String, _ agent: String) -> String { request + "\u{1}" + agent }
    func queueDelta(request: String, agent: String, text: String) {
        pendingDeltas[Self.deltaKey(request, agent), default: ""] += text
    }
    func takeDeltas() -> [(request: String, agent: String, text: String)] {
        let chunks = pendingDeltas; pendingDeltas = [:]
        return chunks.compactMap { key, text in
            let parts = key.components(separatedBy: "\u{1}")
            return parts.count == 2 ? (parts[0], parts[1], text) : nil
        }.sorted { ($0.request, $0.agent) < ($1.request, $1.agent) }
    }
    func dropDeltas(_ request: String, agent: String? = nil) {
        pendingDeltas = pendingDeltas.filter { key, _ in
            let parts = key.components(separatedBy: "\u{1}")
            return !(parts.first == request && (agent == nil || parts.last == agent))
        }
    }
    private func retire(_ request: String) {
        guard retired.insert(request).inserted else { return }
        retiredOrder.append(request)
        while retiredOrder.count > Self.retiredLimit { retired.remove(retiredOrder.removeFirst()) }
    }
}

/// Every room's owner, and the one-live-room lock.
@MainActor final class RoomOwners {
    private(set) var owners: [UUID: RoomOwner] = [:]
    private(set) var onScreen: UUID?
    private let roster: [String]
    init(agents roster: [String] = agents) { self.roster = roster }

    func owner(_ id: UUID) -> RoomOwner? { owners[id] }
    @discardableResult func open(_ id: UUID) -> RoomOwner {
        if let existing = owners[id] { return existing }
        let made = RoomOwner(conversationID: id, agents: roster)
        owners[id] = made
        return made
    }
    /// Closing a working room would end its replies; the lock never allows it.
    @discardableResult func close(_ id: UUID) -> Bool {
        guard let owner = owners[id], !owner.working else { return owners[id] == nil }
        owners.removeValue(forKey: id)
        if onScreen == id { onScreen = nil }
        return true
    }

    /// The room that is working, if any. The lock means there is never more than one,
    /// plus at most `backgroundSlots` rooms left working behind the one on screen.
    var workingRooms: [UUID] { owners.values.filter(\.working).map(\.conversationID) }
    /// Rooms that may keep working while another room is on screen. 0 is the old lock;
    /// with the Staging setting on, the store sets its working-room limit minus the room on screen.
    var backgroundSlots = 0
    /// The one-live-room lock, unchanged from `canChangeConversation`: the on-screen
    /// room can be left only while it is idle.
    var canChangeRoom: Bool { onScreen.flatMap { owners[$0] }.map { !$0.working } ?? true }
    @discardableResult func show(_ id: UUID) -> Bool {
        guard id != onScreen else { open(id); return true }
        // With 0 slots this is exactly `canChangeRoom`. With the setting on, any room can be
        // opened to read; whether it may start work is `mayStartWork`, never the switch.
        guard canChangeRoom || backgroundSlots > 0 else { return false }
        open(id); onScreen = id
        return true
    }
    /// Work starts only in the on-screen room, and only while no other room works.
    func mayStartWork(in id: UUID) -> Bool {
        id == onScreen && workingRooms.filter { $0 != id }.count <= backgroundSlots
    }
}

/// Who a message goes to, read from the room it is sent in, never the on-screen one.
/// Same rules as ConversationStore's `selectedRecipients`, `targets` and `toggleRecipient`.
enum RoomRecipients {
    static func roomParticipants(_ room: Conversation, participants: [String]) -> [String] {
        guard let focused = room.focusedAgent else { return participants }
        guard roomAgents.contains(focused), participants.contains(focused) else { return [] }
        return [focused]
    }
    static func selected(_ room: Conversation, participants: [String], seats: [String: Seat]) -> [String] {
        if room.focusedAgent != nil { return roomParticipants(room, participants: participants) }
        // OpenRouter teammates are never in "everyone": only an explicit invitation reaches them.
        return room.recipient == "team"
            ? participants.filter { (!RemoteTeammatePolicy.isRemote($0) || seats[$0]?.state == "connected") && !OpenRouterSeat.owns($0) }
            : room.recipient.split(separator: ",").map(String.init)
    }
    static func targets(_ room: Conversation, participants: [String], seats: [String: Seat]) -> [String] {
        let chosen = selected(room, participants: participants, seats: seats), inRoom = roomParticipants(room, participants: participants)
        return !chosen.isEmpty && chosen.allSatisfy({ inRoom.contains($0) }) ? inRoom.filter { chosen.contains($0) } : []
    }
    /// Changes only this room's recipients. Returns false when nothing may change.
    @discardableResult static func toggle(_ agent: String, in room: inout Conversation, participants: [String], seats: [String: Seat]) -> Bool {
        guard room.focusedAgent == nil, participants.contains(agent) else { return false }
        var chosen = targets(room, participants: participants, seats: seats)
        if chosen.contains(agent) { chosen.removeAll { $0 == agent } } else { chosen.append(agent) }
        room.recipient = participants.filter { chosen.contains($0) }.joined(separator: ",")
        return true
    }
}
