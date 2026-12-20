import AppKit
import Foundation

// Polish 3 (Jason, Nov 30): readable Narrow + message actions. Synthetic library and rooms only.
//   1. Narrow is wide enough for a comfortable paragraph; the window never changes a room's width.
//   2. A message card keeps Copy, drops Share to Today, and moves Send to Builder off the card;
//      a share icon opens a teammate picker. Each teammate shows the room the share lands in
//      (their own room, or "Share in Collaboration" for a teammate without one, like Hedy).
//      The share is a labeled quote in that room's composer: never sent, never replacing a draft.

@MainActor private final class PolishThreeTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    static var sends = 0
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-polish3-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { Self.sends += 1; throw nativeFailure("Fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

@main struct PolishThreeTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }

        // MARK: 1. Narrow
        check(SiloLayout.narrowRoomWidth == 520 && SiloLayout.minimumRoomWidth == SiloLayout.narrowRoomWidth, "Narrow is 520 pt and nothing goes narrower")
        let body = NSFont(name: SilkwireReadingType.regularName, size: 15) ?? .systemFont(ofSize: 15)
        let prose = "Before the co-op I spent nine years as a ship's navigator, so I like plans with clear waypoints, written checklists and a short note on what changed since the last watch."
        let perCharacter = (prose as NSString).size(withAttributes: [.font: body]).width / CGFloat(prose.count)
        let text = SiloLayout.narrowRoomWidth - 48 - 32 // transcript sides 24 + 24, card sides 16 + 16
        check(text / perCharacter >= 60 && text / perCharacter <= 75, "a Narrow room fits about \(Int(text / perCharacter)) characters a line (60–75 reads comfortably)")
        for preferred in [SiloLayout.narrowRoomWidth, SiloLayout.mediumRoomWidth, SiloLayout.wideRoomWidth] {
            let widths = stride(from: CGFloat(560), through: 3000, by: 40).flatMap { available in (1...4).map { SiloLayout.roomWidth(available: available, columns: $0, preferred: preferred) } }
            check(widths.allSatisfy { $0 == preferred }, "\(Int(preferred)) pt rooms stay \(Int(preferred)) pt in any window, with one to four rooms open (fewer show at once)")
        }
        check(SiloLayout.clampedRoomWidth(460) == 520, "a room saved at the old Narrow opens at the new Narrow")
        let app = try String(contentsOf: URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Sources/Silkwire/SilkwireApp.swift"), encoding: .utf8)
        let writes = app.components(separatedBy: "\n").filter { $0.contains("roomPreferredWidth =") && !$0.contains("@AppStorage") }
        check(writes.count == 2 && writes.allSatisfy { $0.contains("translation.width") || $0.contains("set: { roomPreferredWidth = $0 }") },
              "only dragging a room's edge and the Room width menu change the setting, never the window (\(writes.count) writers)")

        // MARK: 2. The message card's actions (source: the card is drawn inside a live room)
        let card = app.components(separatedBy: "struct TranscriptMessageRow: View, Equatable {").last?.components(separatedBy: "@MainActor final class AppDelegate").first ?? ""
        check(card.contains("CopyFeedbackButton(text: message.text, title: \"Copy message\")"), "Copy stays on the card")
        check(card.contains("MessageShareButton(kind: .message"), "the card has the share icon beside Copy")
        check(!card.contains("Send to Builder…") && !card.contains("ShareToTodayButton") && !card.contains("shareToToday"), "Send to Builder and Share to Today are gone from the card")
        let row = app.components(separatedBy: "@ViewBuilder private func transcriptRow(").last?.components(separatedBy: "    fileprivate var transcript: some View {").first ?? ""
        check(row.contains(".contextMenu {") && row.contains("Button(\"Send to Builder…\") { [store] in store.prepareBuilder(text) }"), "Send to Builder… moved to the card's right-click menu, same action")
        let markdown = try String(contentsOf: URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Sources/Silkwire/MarkdownView.swift"), encoding: .utf8)
        check(markdown.contains("CopyFeedbackButton(text: block.text, title: \"Copy code\")") && markdown.contains("CodeBlockShare(text: block.text)"), "a code block has Copy code and its own share icon")

        // MARK: 3. Who the picker lists, and where each share lands (pure)
        let project = UUID(), other = UUID()
        func room(_ title: String, focused: String? = nil, remote: [String]? = nil, members: [String]? = nil, archived: Bool = false, project id: UUID? = nil, age: Double = 0) -> Conversation {
            var value = Conversation(); value.projectID = id ?? project; value.title = title; value.focusedAgent = focused
            value.remoteParticipants = remote; value.roomMembers = members; value.archived = archived
            value.updatedAt = Date(timeIntervalSince1970: 1_000_000 - age); return value
        }
        let collaboration = room("Collaboration", remote: ["remote-hedy"], age: 50)
        let design = room("Design review", members: ["claude"], age: 10)
        let claudeRoom = room("Claude · one on one", focused: "claude", age: 20)
        let oldClaude = room("Claude · old", focused: "claude", archived: true, age: 1)
        let elsewhere = room("Codex · one on one", focused: "codex", project: other)
        let rooms = [collaboration, design, claudeRoom, oldClaude, elsewhere]
        let names = ["claude": "Claude", "codex": "Codex", "eve": "Eve", "remote-hedy": "Hedy", "remote-ghost": "Ghost"]
        let order = ["eve", "claude", "codex", "remote-hedy", "remote-ghost"]
        let known: Set<String> = ["remote-hedy", "remote-ghost"]
        let fromDesign = MessageShare.destinations(rooms: rooms, project: project, current: design.id, team: ["claude", "codex"], order: order, names: names, knownRemote: known)
        check(fromDesign.map(\.agent) == ["claude", "codex", "remote-hedy"], "the picker lists the Project's teammates and Hedy (in a room here), not a remote teammate in no room (\(fromDesign.map(\.agent)))")
        let claude = fromDesign.first { $0.agent == "claude" }, codex = fromDesign.first { $0.agent == "codex" }, hedy = fromDesign.first { $0.agent == "remote-hedy" }
        check(claude?.room == claudeRoom.id && claude?.ownRoom == true && claude?.line == "In Claude · one on one", "Claude: their own room, named (\(claude?.line ?? "-"))")
        check(codex?.room == collaboration.id && codex?.ownRoom == false && codex?.line == "Share in Collaboration",
              "Codex has no own room and isn't in Design review: an explicit \u{201C}Share in Collaboration\u{201D} (\(codex?.line ?? "-"))")
        check(hedy?.room == collaboration.id && hedy?.line == "Share in Collaboration", "Hedy has no room of her own: \u{201C}Share in Collaboration\u{201D} (\(hedy?.line ?? "-"))")
        let fromCollab = MessageShare.destinations(rooms: rooms + [room("Team two", age: 0)], project: project, current: collaboration.id, team: ["claude", "codex"], order: order, names: names, knownRemote: known)
        check(fromCollab.first { $0.agent == "codex" }?.room == collaboration.id, "a team room the teammate is in wins when it's the room being read")
        let lonely = MessageShare.destinations(rooms: [design], project: project, current: design.id, team: ["claude", "codex"], order: order, names: names, knownRemote: known)
        check(lonely.first { $0.agent == "codex" }?.room == nil && lonely.first { $0.agent == "codex" }?.line == "No room with Codex in this Project", "a teammate in no room here is listed but can't be picked")

        // MARK: 4. The quote
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        let message = MessageShare.quote(.init(kind: .message, text: "First line.\n\nSecond paragraph.", author: "Claude", roomTitle: "Collaboration", at: at))
        check(message.hasPrefix("Quoting Claude in Collaboration (") && message.hasSuffix("):\n> First line.\n>\n> Second paragraph."), "a message is a labeled quote, line by line:\n\(message)")
        let code = "func greet() {\n    if ready {\n\t\tprint(\"hi\")\n    }\n}"
        let codeQuote = MessageShare.quote(.init(kind: .code, text: code, author: "Codex", roomTitle: "Design review", at: nil))
        check(codeQuote == "Code from Codex in Design review:\n```\n" + code + "\n```", "a code block is just the code, indentation and tabs exactly as written:\n\(codeQuote)")
        let fenced = MessageShare.quote(.init(kind: .code, text: "```\ninner\n```", author: "Codex", roomTitle: "R", at: nil))
        check(fenced.contains("\n````\n```\ninner\n```\n````"), "code that contains a fence gets a longer one")
        check(MessageShare.appended("Q", to: "") == "Q\n\n" && MessageShare.appended("Q", to: "My draft  \n") == "My draft\n\nQ\n\n", "an empty composer gets the quote; a draft keeps every word and the quote goes after it")

        // MARK: 5. In a live store: lands in the composer, never sent, never replacing a draft
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("PolishThree-" + UUID().uuidString)
        let root = base.appendingPathComponent("Library")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        SetupModel.shared.reload()
        var booking = Project(); booking.name = "Booking app"; booking.participants = ["claude", "codex"]; booking.autoPlaceholder = false
        var team = Conversation(); team.projectID = booking.id; team.title = "Collaboration"
        team.messages = [Message(author: "Claude", text: "Use the waypoint list for repairs.", state: "completed")]
        var solo = Conversation(); solo.projectID = booking.id; solo.title = "Claude · one on one"; solo.focusedAgent = "claude"; solo.recipient = "claude"
        solo.draft = "My half-written thought"
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team, solo], projects: [booking], preferences: WorkspacePreferences())
        // A Staging store opens any library not marked "staging" as an isolated copy with new room
        // IDs (ConversationStore load), so the IDs below would never match. Marked here (Polish 4).
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in PolishThreeTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        func pump(_ seconds: Double = 0.3) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        pump()
        let picks = store.shareDestinations(from: team.id)
        check(picks.map(\.agent) == ["claude", "codex"], "the live picker lists the Project's teammates (\(picks.map(\.agent)))")
        guard let toClaude = picks.first(where: { $0.agent == "claude" }), let toCodex = picks.first(where: { $0.agent == "codex" }) else { throw nativeFailure("picker rows missing") }
        check(toClaude.room == solo.id && toCodex.room == team.id && toCodex.line == "Share in Collaboration", "Claude's share goes to Claude's room; Codex's to Collaboration")
        let piece = MessageShare.Piece(kind: .message, text: team.messages[0].text, author: "Claude", roomTitle: "Collaboration", at: nil)
        let counts = Dictionary(uniqueKeysWithValues: [team.id, solo.id].map { ($0, store.savedConversation($0)?.messages.count ?? -1) })
        let first = store.shareToComposer(piece, to: toClaude)
        pump(1.0) // the room it opened connects (synthetic) before the next switch
        let soloDraft = store.savedConversation(solo.id)?.draft ?? ""
        check(first == .afterDraft, "sharing to a room with a draft adds after it (\(first))")
        check(soloDraft.hasPrefix("My half-written thought\n\n") && soloDraft.contains("Quoting Claude in Collaboration:\n> Use the waypoint list for repairs."), "the draft is kept word for word and the labeled quote follows it")
        check(store.conversation.id == solo.id, "Claude's room is open, with the quote in its writing box")
        check(store.shareToComposer(piece, to: toClaude) == .alreadyThere && store.savedConversation(solo.id)?.draft == soloDraft, "a second click adds nothing")
        let second = store.shareToComposer(piece, to: toCodex)
        pump()
        check(second == .placed && store.savedConversation(team.id)?.draft == MessageShare.quote(piece) + "\n\n", "into an empty composer, the quote is the whole text (\(second))")
        check(store.savedConversation(solo.id)?.draft == soloDraft, "Claude's room keeps its draft after the next share")
        pump(0.5)
        check(PolishThreeTransport.sends == 0 && [team.id, solo.id].allSatisfy { store.savedConversation($0)?.messages.count == counts[$0] }, "nothing was sent and no message was added")
        let nowhere = MessageShare.Destination(agent: "codex", name: "Codex", room: nil, roomTitle: "", ownRoom: false)
        if case .refused = store.shareToComposer(piece, to: nowhere) { check(true, "a teammate in no room can't receive a share") } else { check(false, "a teammate in no room can't receive a share") }

        print("PolishThreeTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
