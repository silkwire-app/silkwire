import SwiftUI

// Settings redesign 4: one account status per teammate (square marker, every room) and one
// status per room (round marker, that room only). Every value here is read from what the app
// already knows: connector checks, live room seats, room membership. Nothing is guessed.

/// The account, the same in every room. Drawn with a square marker.
enum TeammateAccountMarker: Equatable {
    case signedIn, needsSignIn, notInstalled, notSetUp, couldNotCheck, otherAccountType, notChecked, checking
    /// Picked (in setup or later) but never connected in this library: not installed yet, or
    /// installed and never signed in. A next step, not a fault, so never "Sign in again".
    case noSavedSignIn, needsMacApproval
    case finishSetup

    init(_ status: ConnectorStatus) {
        switch status {
        case .confirmed: self = .signedIn
        case .signedOut: self = .needsSignIn
        case .missing: self = .notInstalled
        case .notChecked: self = .notChecked
        case .unavailable: self = .couldNotCheck
        case .unsupportedAccount: self = .otherAccountType
        }
    }

    var label: String {
        switch self {
        case .noSavedSignIn: return RemoteSavedSignIn.missing.label
        case .needsMacApproval: return RemoteSavedSignIn.needsApproval.label
        case .signedIn: return "Signed in"
        case .needsSignIn: return "Needs sign-in"
        case .notInstalled: return "Not installed"
        case .notSetUp: return "Not set up"
        case .couldNotCheck: return "Couldn't check"
        case .otherAccountType: return "Different account type"
        case .notChecked: return "Not checked yet"
        case .checking: return "Checking…"
        case .finishSetup: return "Finish setup"
        }
    }

    /// A teammate needs attention when its account isn't usable. Not checked yet is not a fault.
    var needsAttention: Bool { [.needsSignIn, .notInstalled, .couldNotCheck, .otherAccountType, .noSavedSignIn, .needsMacApproval].contains(self) }
    var tone: StatusTone {
        switch self {
        case .signedIn: return .ok
        case .needsSignIn, .notInstalled: return .error
        case .couldNotCheck, .otherAccountType, .noSavedSignIn, .needsMacApproval: return .warn
        case .notSetUp, .notChecked, .checking, .finishSetup: return .off
        }
    }
}

/// One room's status for one teammate. Drawn with a round marker.
enum TeammateRoomMarker: Equatable {
    case ready, replying, connecting
    /// Still replying, with no new output for this many minutes (10 or more). Quiet builds are
    /// normal; this only says how long, and that is when it counts as needing attention.
    case quiet(minutes: Int)
    /// The previous reply's outcome wasn't confirmed (needsStop).
    case unconfirmed
    /// Removed from this room on purpose.
    case off
    case notConnected

    static let quietAfter: TimeInterval = 600

    var label: String {
        switch self {
        case .ready: return "Ready"
        case .replying: return "Replying"
        case .connecting: return "Connecting…"
        case .quiet(let minutes): return "No new output for \(minutes) min"
        case .unconfirmed: return "Previous reply unconfirmed"
        case .off: return "Off"
        case .notConnected: return "Not connected"
        }
    }
    /// The Team panel's wording, inside one room.
    var roomLabel: String { self == .off ? "Off in this room" : label }
    /// For narrow lists: the minutes go in the detail.
    var shortLabel: String {
        if case .quiet = self { return "No new output" }
        return self == .unconfirmed ? "Reply unconfirmed" : roomLabel
    }
    var needsAttention: Bool {
        if case .quiet = self { return true }
        return self == .unconfirmed
    }
    var tone: StatusTone {
        switch self {
        case .ready: return .ok
        case .replying, .connecting: return .busy
        case .quiet, .unconfirmed: return .warn
        case .off, .notConnected: return .off
        }
    }
    /// Ordering for summaries: what to say first.
    var rank: Int {
        switch self {
        case .quiet: return 0
        case .unconfirmed: return 1
        case .replying: return 2
        case .connecting: return 3
        case .ready: return 4
        case .notConnected: return 5
        case .off: return 6
        }
    }
}

enum StatusTone { case ok, warn, error, off, busy }

/// One room a teammate belongs to (or was turned off in), with its status and override.
struct TeammateRoomStatus: Identifiable, Equatable {
    var id: UUID
    var title: String
    var marker: TeammateRoomMarker
    var override: RoomTeammateSetting
}

enum TeammateSummary {
    /// The overview's room summary, e.g. "Replying in Collaboration", "Ready in 2 rooms",
    /// "Off in all 2 rooms", "In no rooms yet". Never says "this room".
    static func rooms(_ rooms: [TeammateRoomStatus]) -> (marker: TeammateRoomMarker?, text: String) {
        guard !rooms.isEmpty else { return (nil, "In no rooms yet") }
        let first = rooms.min { $0.marker.rank < $1.marker.rank }!.marker
        let same = rooms.filter { sameKind($0.marker, first) }
        let where_ = same.count == 1 ? same[0].title : "\(same.count) rooms"
        switch first {
        case .quiet: return (first, "No new output in \(where_)")
        case .unconfirmed: return (first, "Reply unconfirmed in \(where_)")
        case .replying: return (first, "Replying in \(where_)")
        case .connecting: return (first, "Connecting in \(where_)")
        case .ready: return (first, "Ready in \(where_)")
        case .notConnected: return (first, same.count == rooms.count && rooms.count > 1 ? "Not connected in all \(rooms.count) rooms" : "Not connected in \(where_)")
        case .off: return (first, rooms.count == 1 ? "Off in \(where_)" : "Off in all \(rooms.count) rooms")
        }
    }
    private static func sameKind(_ a: TeammateRoomMarker, _ b: TeammateRoomMarker) -> Bool {
        if case .quiet = a, case .quiet = b { return true }
        return a == b
    }

    /// "Followed in all 2 rooms." / "Followed in 1 of 2 rooms. 1 room has its own choice."
    static func followed(_ rooms: [TeammateRoomStatus]) -> String {
        let live = rooms.filter { $0.marker != .off }
        let own = live.filter { !$0.override.isDefault }.count
        if live.isEmpty { return "No rooms follow it yet." }
        if own == 0 { return live.count == 1 ? "Followed in its 1 room." : "Followed in all \(live.count) rooms." }
        return "Followed in \(live.count - own) of \(live.count) rooms. \(own) room\(own == 1 ? " has its own choice." : "s have their own choices.")"
    }
}

extension ConversationStore {
    /// One room's seat for a teammate: the open room's, a background room's, or an idle one's.
    func roomSeat(_ agent: String, in id: UUID) -> Seat? {
        if id == conversation.id { return seats[agent] }
        return liveSeats(in: id)?[agent]
    }

    func roomMarker(_ agent: String, in id: UUID, now: Date = Date()) -> TeammateRoomMarker {
        if savedConversation(id)?.removedRoomMembers?.contains(agent) == true { return .off }
        let connection = sidebarConnection(of: agent, in: id)
        if connection == .connected, let seat = roomSeat(agent, in: id), seat.active {
            let quiet = now.timeIntervalSince(seat.lastEventAt ?? seat.startedAt ?? now)
            return quiet >= TeammateRoomMarker.quietAfter ? .quiet(minutes: Int(quiet / 60)) : .replying
        }
        switch connection {
        case .connected: return .ready
        case .connecting: return .connecting
        case .needsStop, .unknown: return .unconfirmed
        case .offHere: return .off
        case .disconnectedHere, .notConnected: return .notConnected
        }
    }

    /// Every unarchived room with this teammate, plus rooms of its Projects that turned it off.
    func teammateRooms(_ agent: String, now: Date = Date()) -> [TeammateRoomStatus] {
        let rooms = conversations.map { $0.id == conversation.id ? conversation : $0 }
        return rooms.compactMap { room -> TeammateRoomStatus? in
            guard !room.archived, !isBootstrapRoom(room) else { return nil }
            // A one-on-one belongs to its one teammate only (the old "Rooms with" list showed
            // every Project teammate in every one-on-one).
            let roster = RoomRecipients.roomParticipants(room, participants: participants(in: room, project: room.projectID.flatMap(savedProject)))
            let member = roster.contains(agent)
            let removed = room.removedRoomMembers?.contains(agent) == true
            guard member || removed else { return nil }
            return TeammateRoomStatus(id: room.id, title: room.title, marker: removed ? .off : roomMarker(agent, in: room.id, now: now),
                                      override: room.teamOverrides?[agent] ?? RoomTeammateSetting())
        }
    }

    /// The account, in one status. Grok not created yet is "Not set up".
    func accountMarker(_ agent: String) -> TeammateAccountMarker {
        if agent == "grok" && !preferences.grok.created { return .notSetUp }
        if RemoteTeammatePolicy.isRemote(agent) {
            if seats[agent]?.state == "connected" || conversations.contains(where: { !$0.archived && roomSeat(agent, in: $0.id)?.state == "connected" }) {
                return .signedIn
            }
            let observed = RemoteOpenClawCatalog.records.first { $0.agent == agent }.flatMap {
                RemoteOpenClawRuntimes.savedSignIn($0.id, privateTest: environment.remoteTest)
            } ?? connectionDetails.first { $0.agent == agent }?.remoteSavedSignIn
            if observed == .needsApproval { return .needsMacApproval }
            if observed == .missing { return .noSavedSignIn }
        }
        if let detail = connectionDetails.first(where: { $0.agent == agent }) {
            let marker = TeammateAccountMarker(detail.connectorStatus)
            if [.needsSignIn, .notInstalled].contains(marker), ["claude", "codex"].contains(agent), !hasConnectedAccount(agent) { return .finishSetup }
            return marker
        }
        return connectionsLoading ? .checking : .notChecked
    }
    // Setup records built-ins after confirmation, even before their first room.
    // An older project's membership alone is not evidence of a login.
    func hasConnectedAccount(_ agent: String) -> Bool {
        preferences.addedTeammates?.contains(agent) == true || everConnected(agent)
    }
    /// Whether this teammate ever had a provider session in any room of this library: the
    /// only evidence Silkwire has that it was once signed in here.
    func everConnected(_ agent: String) -> Bool {
        conversation.identities[agent] != nil || conversations.contains { $0.identities[agent] != nil }
    }

    func teammateNeedsAttention(_ agent: String, now: Date = Date()) -> Bool {
        accountMarker(agent).needsAttention || teammateRooms(agent, now: now).contains { $0.marker.needsAttention }
    }

    /// Rooms where the teammate is connected right now (open room, side columns, background).
    func liveRooms(of agent: String) -> [TeammateRoomStatus] {
        teammateRooms(agent).filter { roomSeat(agent, in: $0.id)?.state == "connected" }
    }

    /// Whether a room has a reply running (or is connecting) right now.
    func roomIsBusy(_ id: UUID) -> Bool {
        if id == conversation.id { return busy || connecting }
        return backgroundRoomActivities.contains { $0.id == id } || columnState(id)?.busy == true || columnState(id)?.connecting == true
    }

    struct DisconnectReport: Equatable {
        var disconnected: [String] = []
        /// Rooms that didn't confirm, with why, in plain words.
        var stillConnected: [(title: String, reason: String)] = []
        static func == (a: Self, b: Self) -> Bool { a.disconnected == b.disconnected && a.stillConnected.map(\.title) == b.stillConnected.map(\.title) && a.stillConnected.map(\.reason) == b.stillConnected.map(\.reason) }
    }

    /// Ends the teammate's session in every room where it is connected now. A room counts as
    /// disconnected only once it confirms; a busy room that refuses is reported as still
    /// connected, with why (Codex review). Accounts, sign-ins and conversations are untouched.
    func disconnectEverywhere(_ agent: String, waitSteps: Int = 50, done: @escaping @MainActor (DisconnectReport) -> Void) {
        let rooms = liveRooms(of: agent)
        let busyAtStart = Set(rooms.filter { roomIsBusy($0.id) }.map(\.id))
        for room in rooms { inRoom(room.id) { disconnectAgent(agent) } }
        Task { @MainActor [weak self] in
            for _ in 0..<max(1, waitSteps) {
                guard let self else { return }
                if rooms.allSatisfy({ self.roomSeat(agent, in: $0.id)?.state == "disconnected" }) { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let self else { return }
            var report = DisconnectReport()
            for room in rooms {
                if self.roomSeat(agent, in: room.id)?.state == "disconnected" { report.disconnected.append(room.title) }
                else {
                    let busy = busyAtStart.contains(room.id) || self.roomIsBusy(room.id)
                    report.stillConnected.append((room.title, busy ? "a reply is still running there. Stop it or let it finish, then try again." : "the room didn't confirm. Try again."))
                }
            }
            done(report)
        }
    }
}
