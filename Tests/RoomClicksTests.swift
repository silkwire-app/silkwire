import Foundation
import AppKit

// Rooms round, item 1: swallowed room clicks. Every teammate takes a while to connect
// (Grok 3 s, everyone else 1.5 s), the way Jason's live rooms do.
//
//  0. Repro: the open room is still connecting and Jason clicks another room. Before the fix
//     `selectConversation` returned false with no notice (`leaveWorkingRoomRefusal`: the
//     `!connecting` guard), so the click did nothing and the highlight stayed put.
//  a. Click 4 rooms within 2 s, each still connecting when the next click lands: every click
//     opens its room at once, so there are 4 new columns; the last one clicked is the open
//     room; every room's draft is intact; nobody's connection was restarted.
//  b. While Grok is still connecting in his room, click Eve: Eve's room opens and stays open
//     when Grok finishes connecting in his own column.
//  c. While a reply streams in Collaboration, open another room: the reply keeps streaming
//     in Collaboration's own column; the new room is open; both drafts intact.
//  d. With the Staging setting off (one live room), a refused click always says why.
//
// The deck below does what the window does on a sidebar click (SiloNavigator.synced, then
// showPanes with every other column). Synthetic transports and fixture libraries under
// TMPDIR only; no provider is contacted.

@MainActor private final class RCTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String, roomID: String
    var connects = 0, closed = false, connectedAt: Date?
    var streaming: Task<Void, Never>?
    static var delays: [String: Double] = [:]
    init(agent: String, roomID: String) { self.agent = agent; self.roomID = roomID }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        connects += 1
        try await Task.sleep(for: .milliseconds(Int((Self.delays[agent] ?? 0) * 1000)))
        identity = saved ?? ProviderIdentity(id: "synthetic-clicks-\(agent)-" + UUID().uuidString.prefix(8), started: false)
        connectedAt = Date(); return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        // A reply that keeps streaming until Stop.
        streaming = Task { @MainActor [weak self] in
            var n = 0
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)); guard let self, !self.closed else { return }; n += 1; self.eventHandler?(.delta(" chunk-\(n)")) }
        }
    }
    func stop() async throws { streaming?.cancel(); eventHandler?(.finished(status: "interrupted", message: "Synthetic Stop")) }
    func stopPrevious() async throws {}
    func close() { closed = true; streaming?.cancel() }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic inspection only") }
}

@MainActor private final class RCFixture {
    let root: URL
    var store: ConversationStore!
    var deck = ConversationDeck()
    let collab: UUID, eve: UUID, claude: UUID, codex: UUID, grok: UUID, spare: UUID
    final class Box { var made: [RCTransport] = [] }
    let box = Box()
    init(background: Bool = true) throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RoomClicks-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var project = Project(); project.name = "Synthetic Project"; project.participants = ["eve", "claude", "codex", "grok"]
        func room(_ title: String, recipient: String, focused: String? = nil) -> Conversation {
            var value = Conversation(); value.title = title; value.projectID = project.id; value.recipient = recipient; value.focusedAgent = focused
            value.messages = [Message(author: "Jason", text: title + " earlier line.", state: "sent")]
            value.draft = "Draft in " + title
            return value
        }
        let rooms = [room("Collaboration", recipient: "eve,claude,codex"), room("Eve", recipient: "eve", focused: "eve"),
                     room("Claude", recipient: "claude", focused: "claude"), room("Codex", recipient: "codex", focused: "codex"),
                     room("Grok", recipient: "grok", focused: "grok"), room("Spare", recipient: "eve", focused: "eve")]
        collab = rooms[0].id; eve = rooms[1].id; claude = rooms[2].id; codex = rooms[3].id; grok = rooms[4].id; spare = rooms[5].id
        var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"
        var workspace = ConversationWorkspace(activeID: collab, conversations: rooms, projects: [project], preferences: preferences); workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: root), box = self.box
        store = ConversationStore(directory: root, transportFactory: { agent, roomID in
            let fake = RCTransport(agent: agent, roomID: roomID); box.made.append(fake); return fake
        }, environment: environment, workspaceSandbox: environment)
        store.completionHandler = { _ in }; store.builderCompletionHandler = {}
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
        store.setBackgroundRoom(background)
        deck = SiloNavigator.synced(deck, current: store.conversation.id, available: Set(rooms.map(\.id)))
    }
    deinit { try? FileManager.default.removeItem(at: root) }
    func wait(_ label: String, seconds: Double = 10, _ predicate: () -> Bool) async throws {
        for _ in 0..<Int(seconds * 100) { if predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw nativeFailure("Fixture timeout: " + label)
    }
    /// A sidebar click, as the window handles it.
    @discardableResult func click(_ id: UUID) -> Bool {
        let opened = store.selectConversation(id)
        if opened { deck = SiloNavigator.synced(deck, current: store.conversation.id, available: Set(store.conversations.map(\.id))) }
        store.showPanes(deck.openIDs.filter { $0 != store.conversation.id })
        return opened
    }
    var columns: [UUID] { deck.openIDs }
    func draft(_ id: UUID) -> String { id == store.conversation.id ? store.conversation.draft : store.savedConversation(id)?.draft ?? "" }
    func title(_ id: UUID) -> String { store.savedConversation(id)?.title ?? "?" }
    func transports(_ agent: String, in room: UUID) -> [RCTransport] { box.made.filter { $0.agent == agent && $0.roomID == room.uuidString.lowercased() } }
    func seat(_ agent: String, in room: UUID) -> String? { store.roomSeat(agent, in: room)?.state }
    func connecting(_ room: UUID) -> Bool { room == store.conversation.id ? store.connecting : store.columnState(room)?.connecting == true }
}

@main struct RoomClicksTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        RCTransport.delays = ["grok": 3.0, "eve": 1.5, "claude": 1.5, "codex": 1.5]

        // 0. Repro.
        do {
            let f = try RCFixture()
            f.store.connect()
            check(f.store.connecting, "repro: Collaboration is still connecting (1.5 s)")
            let opened = f.click(f.eve)
            print("repro: selectConversation while connecting returned \(opened), notice: \(f.store.roomSwitchNotice ?? "none"), status: \(f.store.status)")
            check(opened, "a click on Eve while Collaboration is still connecting opens Eve")
            check(f.store.conversation.id == f.eve, "Eve is the open room straight away")
            try await f.wait("Collaboration connects in its column") { ["eve", "claude", "codex"].allSatisfy { f.seat($0, in: f.collab) == "connected" } }
            check(["eve", "claude", "codex"].allSatisfy { f.transports($0, in: f.collab).count == 1 }, "Collaboration kept its one connection per teammate (nothing restarted)")
            check(f.store.conversation.id == f.eve, "and Eve is still the open room once Collaboration has connected")
        }

        // a. Four rooms within 2 s.
        do {
            let f = try RCFixture()
            f.store.connect()
            let start = Date()
            var results: [Bool] = []
            for id in [f.eve, f.claude, f.codex, f.grok] {
                results.append(f.click(id))
                try await Task.sleep(for: .milliseconds(450))
            }
            let elapsed = Date().timeIntervalSince(start)
            check(elapsed < 2.0, String(format: "four clicks landed within %.1f s", elapsed))
            check(results == [true, true, true, true], "every click opened its room (\(results))")
            check(Set(f.columns) == [f.collab, f.eve, f.claude, f.codex, f.grok] && f.columns.count == 5, "4 new columns beside Collaboration (\(f.columns.map(f.title)))")
            check(f.store.conversation.id == f.grok, "the last room clicked (Grok) is the open room")
            check(Set(f.store.paneRooms) == [f.collab, f.eve, f.claude, f.codex], "the other four are live columns")
            try await f.wait("everyone connected", seconds: 12) {
                f.seat("grok", in: f.grok) == "connected" && f.seat("eve", in: f.eve) == "connected" && f.seat("claude", in: f.claude) == "connected"
                    && f.seat("codex", in: f.codex) == "connected" && ["eve", "claude", "codex"].allSatisfy { f.seat($0, in: f.collab) == "connected" }
            }
            check(true, "every room finished connecting inside its own column")
            check(f.store.conversation.id == f.grok, "Grok is still the open room after everyone connected")
            let one = [(f.collab, ["eve", "claude", "codex"]), (f.eve, ["eve"]), (f.claude, ["claude"]), (f.codex, ["codex"]), (f.grok, ["grok"])]
            check(one.allSatisfy { room, agents in agents.allSatisfy { f.transports($0, in: room).count == 1 && !f.transports($0, in: room)[0].closed } },
                  "no connection was closed or restarted by a click")
            check([f.collab, f.eve, f.claude, f.codex, f.grok].allSatisfy { f.draft($0) == "Draft in " + f.title($0) }, "every room's draft is intact")
        }

        // b. Grok still connecting, click Eve.
        do {
            let f = try RCFixture()
            f.click(f.grok)
            f.store.connect()  // Grok's room is open and connecting (3 s)
            try await f.wait("Grok room open") { f.store.conversation.id == f.grok && f.store.connecting }
            try await Task.sleep(for: .milliseconds(500))
            check(f.connecting(f.grok), "Grok is still connecting")
            check(f.click(f.eve), "a click on Eve while Grok connects opens Eve")
            check(f.store.conversation.id == f.eve && f.columns.contains(f.grok), "Eve's room is open; Grok's stays as a column")
            try await f.wait("Grok connected in his column") { f.seat("grok", in: f.grok) == "connected" }
            check(f.store.conversation.id == f.eve, "when Grok finishes connecting, Eve's room is still the open room")
            check(f.transports("grok", in: f.grok).count == 1, "Grok connected once (his connection carried on in his column)")
            check(f.draft(f.eve) == "Draft in Eve" && f.draft(f.grok) == "Draft in Grok", "both drafts intact")
        }

        // c. A reply streaming in Collaboration.
        do {
            let f = try RCFixture()
            f.store.connect()
            try await f.wait("Collaboration connected") { !f.store.connecting && f.store.seats["eve"]?.state == "connected" }
            let kept = "Draft in Collaboration"
            f.store.conversation.recipient = "eve"; f.store.conversation.draft = "Please write a long answer."
            f.store.send()
            try await f.wait("Eve replying") { f.store.busy && f.store.seats["eve"]?.active == true && (f.store.conversation.messages.last?.text.contains("chunk-1") ?? false) }
            f.store.conversation.draft = kept
            check(f.click(f.claude), "a click on Claude while Eve replies in Collaboration opens Claude")
            check(f.store.conversation.id == f.claude && f.store.paneRooms.contains(f.collab), "Claude's room is open; Collaboration stays a live column")
            func replyText() -> String { f.store.savedConversation(f.collab)?.messages.last?.text ?? "" }
            let before = replyText()
            try await Task.sleep(for: .milliseconds(700))
            let after = replyText()
            check(after.count > before.count && f.store.columnState(f.collab)?.busy == true, "the reply keeps streaming into Collaboration's own column (\(before.count) → \(after.count) characters)")
            check(!(f.store.conversation.messages.last?.text.contains("chunk") ?? false), "none of it lands in Claude's room")
            check(f.draft(f.collab) == kept && f.draft(f.claude) == "Draft in Claude", "both drafts intact")
            f.store.stop(in: f.collab)
        }

        // d. Setting off: one live room. A refused click always says why.
        do {
            let f = try RCFixture(background: false)
            f.store.connect()
            let opened = f.click(f.eve)
            check(!opened && f.store.conversation.id == f.collab, "with one live room, leaving a room that is still connecting waits")
            check(f.store.roomSwitchNotice?.isEmpty == false, "and says why: \(f.store.roomSwitchNotice ?? "nothing")")
        }

        // Item 3: Grok's room said "Needs attention" while Grok showed Connected. The trigger was
        // his last reply (Nov 20), which had failed; the row now says exactly that.
        do {
            RCTransport.delays = [:]
            let f = try RCFixture()
            check(f.click(f.grok), "open Grok's room")
            f.store.connect()
            try await f.wait("Grok connected") { f.store.seats["grok"]?.state == "connected" && !f.store.connecting }
            var failed = Message(author: "Grok", text: "", state: "failed"); failed.detail = "Grok disconnected or returned an invalid reply. Nothing was resent."
            f.store.conversation.messages.append(failed)
            check(f.click(f.eve), "open Eve's room; Grok's stays a column")
            try await f.wait("Grok's column live") { f.seat("grok", in: f.grok) == "connected" }
            let row = f.store.sidebarRoomActivity(f.store.savedConversation(f.grok)!).steady.detail ?? ""
            check(row == "Grok's last reply failed", "Grok's row names what needs attention: \(row)")
            check(row != "Needs attention", "and no longer says a bare Needs attention while Grok is connected")
            check(ConversationStore.attentionWords(Message(author: "Jason", text: "", state: "failed")) == "Your last message wasn't sent", "Jason's own unsent message says so")
            check(ConversationStore.attentionWords(Message(author: "Codex", text: "", state: "unconfirmed")) == "Codex's last reply is unconfirmed", "an unconfirmed reply says so")
            check(ConversationStore.attentionWords(Message(author: "Codex", text: "", state: "completed")) == nil, "a finished reply needs nothing")
        }

        // Item 2: routine status words never show; a room's activity shows in its own column.
        check(RoomStatusNote.note(status: "Conversation opened. Its replies are still coming in.", busy: true, connecting: false, needsConnection: false) == nil, "\"Conversation opened. Its replies are still coming in.\" is never shown")
        check(RoomStatusNote.note(status: "Conversation opened. Its agents are still connected.", busy: false, connecting: false, needsConnection: false) == nil, "\"Conversation opened. Its agents are still connected.\" is never shown")
        check(RoomStatusNote.note(status: "Connecting your team…", busy: false, connecting: true, needsConnection: false) == "Connecting your team…", "a room still connecting says so in its column")
        check(RoomStatusNote.note(status: "Conversation opened. Connect your team to continue.", busy: false, connecting: false, needsConnection: true) == RoomStatusNote.notConnected, "a room that isn't connected says so plainly")
        check(RoomStatusNote.note(status: "Could not export this conversation. Disk full.", busy: false, connecting: false, needsConnection: false) == "Could not export this conversation. Disk full.", "a real problem still shows, in its room's column")
        check(RoomStatusNote.note(status: "The team is discussing…", busy: true, connecting: false, needsConnection: false) == nil, "reply-in-progress words aren't repeated (the chat shows who is replying)")
        let refusal = "Finish or stop the current reply before switching conversations."
        check(RoomStatusNote.note(status: refusal, busy: true, connecting: false, needsConnection: false, notice: refusal) == refusal, "a refused click says why in the room's column, even mid-reply")
        check(RoomStatusNote.note(status: "Stopping Claude. The rest of the team keeps going.", busy: true, connecting: false, needsConnection: false, notice: refusal) == nil, "once newer words replace it, the refusal goes")

        // Items 2 and 4, in the window's source (SilkwireApp.swift is not in the test core).
        let app = (try? String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)) ?? ""
        let header = app.components(separatedBy: "private var conversationHeader: some View {").dropFirst().first?.components(separatedBy: "private var siteSearchField").first ?? ""
        check(!header.isEmpty, "found the window header in the source")
        check(!header.contains("Text(store.status)") && !header.contains("store.currentAgent") && !header.contains("RoomReplyDetails"), "item 2: the window header shows no room status")
        check(!header.contains("RoomHeaderAvatars") && !app.contains("RoomHeaderAvatars("), "item 4: no teammate circles next to Search")
        check(app.contains("statusNote: RoomStatusNote.note(status: store.status"), "item 2: the open room's column shows its own status note")
        // Onboarding polish 1: the column asks RoomReplySummary.showsCompleted, which also holds the
        // details back while a question is open, so the header and the sidebar agree.
        check(app.contains("if RoomReplySummary.showsCompleted(status: state.status, openAsks: asks), let summary"), "item 2: every column, the open one included, shows its own reply details")
        check(RoomReplySummary.showsCompleted(status: RoomReplySummary.completedStatus, openAsks: 0), "item 2: a finished room with no open question shows its reply details")
        check(app.contains("Button { openFromSidebar(room.id, question: status.question) }") && app.contains("typingRoom = nil; syncDeck()"), "item 1: a sidebar click moves the highlight to the room it opens")

        print("RoomClicksTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
