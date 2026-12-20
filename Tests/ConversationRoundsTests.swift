import Foundation
import AppKit
import SwiftUI

@MainActor private final class RoundsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    var requests: [String] = []
    var images: [[Attachment]] = []
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = saved ?? ProviderIdentity(id: UUID().uuidString); return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text); requests.append(requestID); images.append(attachments)
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Stopped")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic inspection") }
}

private final class RoundSaveGate: WorkspacePersister, @unchecked Sendable {
    let target: URL
    private let condition = NSCondition()
    private var held = false, consumed = false, released = false
    var entered: Bool { condition.lock(); defer { condition.unlock() }; return held }
    init(_ target: URL) { self.target = target }
    func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
    func persist(_ workspace: ConversationWorkspace, revision: UInt64) throws {
        let hasInvitation = workspace.conversations.contains { room in
            room.messages.contains { $0.author == "Silkwire" && $0.detail == "Chime-in" && $0.state == "sending" }
        }
        condition.lock()
        if hasInvitation && !consumed {
            consumed = true; held = true
            while !released {
                guard condition.wait(until: Date().addingTimeInterval(15)) else { condition.unlock(); throw nativeFailure("Round save gate timed out") }
            }
        }
        condition.unlock()
        try JSONEncoder().encode(workspace).write(to: target, options: .atomic)
    }
}

@main struct ConversationRoundsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL " + label) }
        }
        let team = ["claude", "codex"]
        let a = UUID(), b = UUID()
        func fresh(_ id: UUID = UUID(), _ count: Int = 2) -> ConversationRounds {
            ConversationRounds(roomID: id, messageID: UUID().uuidString, seats: team, rounds: count)
        }
        func turn(_ state: inout ConversationRounds, _ agent: String, _ request: String, pass: Bool = false, status: String = "completed", ask: TeammateAsk? = nil) {
            check(state.reserve(agent, request: request), "reserve " + request)
            state.started(request)
            state.finish(request, status: status, pass: pass, content: !pass, ask: ask)
        }
        func next(_ state: inout ConversationRounds) -> String? { state.candidate(roster: team, connected: team) }

        check(ConversationRounds.choices == [1, 2, 3, 5] && ConversationRounds.setting(nil) == 2, "round choices and default")
        check(ConversationRounds.setting(4) == 2, "invalid saved setting falls back")
        var state = fresh()
        turn(&state, "claude", "first-pass", pass: true)
        turn(&state, "codex", "only-substantive")
        check(next(&state) == nil && state.rest == .quiet, "ordinary replies and passes do not invite another turn")
        check(state.replies == 2 && state.used == 2, "only the first round used its reserved turns")

        var targeted = ConversationRounds(roomID: UUID(), messageID: "targeted", seats: team, rounds: 2, firstTurns: ["claude"])
        turn(&targeted, "claude", "targeted-first", ask: TeammateAsk(to: "codex", question: "Join this exchange?"))
        check(next(&targeted) == nil && targeted.allowance == 2 && targeted.unanswered.isEmpty, "asks cannot reach an unchosen seated teammate")
        check(!targeted.reserve("codex", request: "not-chosen"), "a reservation cannot reach an unchosen teammate")
        var only = ConversationRounds(roomID: UUID(), messageID: "only", seats: team, rounds: 2, firstTurns: ["claude"])
        turn(&only, "claude", "only-first")
        check(next(&only) == nil, "plain targeted messages don't invite unaddressed seats")
        for rounds in ConversationRounds.choices {
            var bounded = fresh(UUID(), rounds)
            for index in 0..<30 {
                guard let agent = next(&bounded) else { break }
                turn(&bounded, agent, "choice-\(rounds)-\(index)", ask: TeammateAsk(to: agent == "claude" ? "codex" : "claude", question: "More?"))
            }
            check(bounded.used == rounds * team.count, "setting \(rounds) enforces its seated reply cap")
        }

        var shared = fresh()
        shared.beginFirstRound("shared-root")
        check(shared.used == 2 && shared.owns("shared-root"), "one first-round dispatch reserves every chosen reply in the shared budget")
        shared.started("shared-root", agent: "claude")
        shared.finish("shared-root", agent: "claude", status: "completed", pass: true, content: false, ask: nil)
        shared.started("shared-root", agent: "codex")
        shared.finish("shared-root", agent: "codex", status: "completed", pass: false, content: true, ask: TeammateAsk(to: "claude", question: "Earlier speaker?"))
        check(shared.replies == 2 && next(&shared) == nil && !shared.reserve("claude", request: "too-early"), "later rounds cannot start before the shared first dispatch settles")
        shared.settleFirstRound("shared-root")
        check(next(&shared) == "claude", "the explicit question invites the earlier speaker after round one")
        shared.finish("shared-root", agent: "codex", status: "completed", pass: false, content: true, ask: nil)
        check(shared.replies == 2 && shared.used == 2, "duplicate first-round finish cannot double-count or reset budget")
        var previous = shared
        for message in 1...3 {
            var later = fresh()
            later.inheritQuestions(from: previous)
            check(later.unanswered.count == 1 && later.unanswered[0].carried == true && later.unanswered[0].invited, "unanswered question remains listed once without another invitation, message \(message)")
            previous = later
        }
        previous = shared
        for message in 1...3 {
            var later = fresh()
            later.inheritQuestions(from: previous)
            turn(&later, "codex", "question-message-\(message)", ask: TeammateAsk(to: "claude", question: "Earlier speaker?"))
            check(later.unanswered.count == 1, "repeated identical question does not duplicate the carried record, message \(message)")
            previous = later
        }
        var differentRoster = ConversationRounds(roomID: a, messageID: "chosen-change", seats: ["codex"], rounds: 2)
        differentRoster.inheritQuestions(from: shared)
        check(differentRoster.unanswered.count == 1, "changing chosen teammates does not erase an unanswered display record")
        var answered = fresh(); answered.inheritQuestions(from: shared)
        answered.answerQuestion(from: "codex", reference: TeammateAsk(to: "codex", question: "Earlier speaker?"))
        check(answered.unanswered.count == 1, "a different teammate cannot acknowledge someone else's answer")
        answered.answerQuestion(from: "claude", reference: TeammateAsk(to: "codex", question: "Earlier speaker?"))
        check(answered.unanswered.isEmpty, "explicit matching answer removes a carried question")
        var afterAnswer = fresh(); afterAnswer.inheritQuestions(from: answered)
        check(afterAnswer.unanswered.isEmpty, "an answered question does not reappear on the next message")
        var dismissed = fresh()
        dismissed.inheritQuestions(from: shared)
        dismissed.dismissQuestion(0)
        check(dismissed.unanswered.isEmpty && dismissed.questions[0].dismissed == true, "Jason can dismiss an inherited unanswered question")
        let dismissedCopy = try JSONDecoder().decode(ConversationRounds.self, from: JSONEncoder().encode(dismissed))
        var afterDismiss = fresh(); afterDismiss.inheritQuestions(from: dismissedCopy)
        check(afterDismiss.unanswered.isEmpty, "dismissal survives saving and does not carry over")

        let plain = TeammateAsks.extract("Discussing Codex and quoting ‘Codex’", roster: team)
        check(plain.ask == nil && plain.text.contains("Codex"), "plain names cannot summon teammates")
        let marker = "<<ASK_TEAMMATE {\"to\":\"codex\",\"question\":\"What about {this} >> detail?\"}>>"
        let parsed = TeammateAsks.extract("An idea. " + marker + " " + marker, roster: team)
        check(parsed.ask?.to == "codex" && !parsed.text.contains("<<"), "balanced JSON stripped; repeated marker emits one request")
        check(TeammateAsks.extract(marker, roster: ["claude"]).ask == nil, "absent teammate ignored")
        check(TeammateAsks.extract("<<ASK_TEAMMATE {\"to\":\"stranger\",\"question\":\"Hi?\"}>>", roster: team).ask == nil, "unknown teammate ignored")
        check(TeammateAsks.visibleText("hello <<ASK_TEAM", streaming: true) == "hello ", "partial protocol hidden while streaming")

        state = fresh()
        turn(&state, "claude", "ask-1", ask: parsed.ask)
        turn(&state, "codex", "initial-codex", pass: true)
        check(next(&state) == "codex", "explicit request gets the next turn after both initial turns")
        turn(&state, "codex", "answer-1", pass: true)
        check(state.unanswered.count == 1, "PASS leaves a direct question unanswered")
        check(!state.reserve("codex", request: "duplicate-without-new"), "one explicit request cannot summon a second turn")

        state = fresh()
        for index in 0..<50 {
            guard let agent = next(&state) else { break }
            let target = agent == "claude" ? "codex" : "claude"
            turn(&state, agent, "loop-\(index)", ask: TeammateAsk(to: target, question: "Again \(index)?"))
        }
        check(state.used == 4 && state.replies == 4 && state.allowance == 4, "ping-pong never resets the shared budget or breaks the hard cap")
        check(state.rest == .limit && state.unanswered.contains { $0.question == "Again 3?" }, "budget rest preserves the final open question")
        check(!state.reserve("claude", request: "malicious-extra"), "even a malicious reservation cannot exceed the cap")
        let encoded = try JSONEncoder().encode(state)
        check(try JSONDecoder().decode(ConversationRounds.self, from: encoded) == state, "all policy evidence round-trips")

        var spent = fresh()
        turn(&spent, "claude", "initial-a", ask: TeammateAsk(to: "codex", question: "Comment?"))
        turn(&spent, "codex", "initial-b")
        turn(&spent, "codex", "follow-up-failed", status: "timed-out")
        check(spent.used == 3 && spent.replies == 2 && next(&spent) == nil,
              "a timed-out follow-up spends its slot and cannot create a handoff")

        var timeout = fresh()
        turn(&timeout, "claude", "timeout", pass: true, status: "timed-out")
        turn(&timeout, "codex", "other-pass", pass: true)
        check(next(&timeout) == nil && timeout.rest == .interrupted && timeout.restText != state.restText, "timeout is not PASS; failure and budget rest differ")
        check(timeout.restText != "Everyone's had their say" && timeout.replies == 1, "timeout cannot claim everyone declined or inflate the completed reply counter")
        for status in ["disconnected", "cancelled"] {
            var failed = fresh()
            turn(&failed, "claude", status, pass: true, status: status)
            turn(&failed, "codex", status + "-other", pass: true)
            check(next(&failed) == nil && failed.rest == .interrupted, status + " is not PASS")
        }
        var stopped = fresh()
        turn(&stopped, "claude", "stop-source", ask: parsed.ask)
        stopped.end()
        check(next(&stopped) == nil && !stopped.reserve("codex", request: "after-stop"), "Stop drops invitations without resending")
        var restarted = fresh()
        turn(&restarted, "claude", "restart-source", ask: parsed.ask)
        restarted.reopened()
        check(next(&restarted) == nil && restarted.unanswered.count == 1, "restart keeps unanswered evidence and drops invitations")

        // Interleave two live policies, persist both through the actual SQLite layer,
        // reopen, and keep evaluating them independently. No global/current room.
        var sa = fresh(a, 3), sb = fresh(b, 1)
        turn(&sa, "claude", "a-1", pass: true)
        turn(&sb, "claude", "b-1", ask: parsed.ask)
        turn(&sa, "codex", "a-2", ask: TeammateAsk(to: "claude", question: "A private?"))
        turn(&sb, "codex", "b-2", ask: TeammateAsk(to: "claude", question: "B private?"))
        _ = next(&sb)
        let base = SilkwireTemporary.directory.appendingPathComponent("ConversationRounds-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        var project = Project(); project.participants = team
        var ra = Conversation(); ra.id = a; ra.projectID = project.id; ra.rounds = sa; ra.conversationRounds = 3
        var rb = Conversation(); rb.id = b; rb.projectID = project.id; rb.rounds = sb; rb.conversationRounds = 1
        let workspace = ConversationWorkspace(activeID: a, conversations: [ra, rb], projects: [project])
        let db = base.appendingPathComponent("rounds.sqlite"), media = FolderMedia(directory: base.appendingPathComponent("Media"))
        let writer = try SQLiteWorkspacePersister(database: LibraryDatabase(url: db), media: media)
        try writer.persist(workspace, revision: 1)
        let reopened = try SQLiteWorkspacePersister(database: LibraryDatabase(url: db), media: media)
        let loaded = try reopened.load()!
        sa = loaded.conversations[0].rounds!; sb = loaded.conversations[1].rounds!
        check(sa.roomID == a && sb.roomID == b && sa.allowance == 6 && sb.allowance == 2, "SQLite reopen preserves independent rooms and budgets")
        check(next(&sa) == "claude" && sb.rest == .limit && sa.replies == 2 && sb.replies == 2, "two rooms keep separate counters and rest states")
        check(sb.unanswered.contains { $0.question == "B private?" } && sa.unanswered.map(\.question) == ["A private?"], "open questions never cross rooms")

        // Real ConversationStore + NativeRoom event path, using held fake transports.
        let root = base.appendingPathComponent("Store")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var room = Conversation(); room.projectID = project.id
        var preferences = WorkspacePreferences(); preferences.readFirst = true; preferences.openFloor = true
        try JSONEncoder().encode(ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)).write(to: root.appendingPathComponent("workspace.json"))
        var transports: [String: RoundsTransport] = [:]
        let environment = WorkspaceEnvironment(staging: false, library: root)
        let store = ConversationStore(directory: root, transportFactory: { agent, _ in
            let fake = RoundsTransport(); transports[agent] = fake; return fake
        }, environment: environment, workspaceSandbox: environment, sqlite: false)
        store.completionHandler = { _ in }
        func wait(_ label: String, _ predicate: () -> Bool) async throws {
            for _ in 0..<500 { if predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
            throw nativeFailure("Timed out: " + label + " · " + store.status)
        }
        store.connect()
        try await wait("connect") { !store.connecting && team.allSatisfy { store.seats[$0]?.state == "connected" } }
        let image = Attachment(name: "round.png", mimeType: "image/png", data: Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aX1cAAAAASUVORK5CYII=")!)
        let file = Attachment(name: "brief.txt", mimeType: "text/plain", data: Data("ROUND_ATTACHMENT_EVIDENCE".utf8))
        store.conversation.draft = "Discuss a synthetic idea"
        store.conversation.draftAttachments = [image, file]
        store.send()
        let sharedRoot = store.conversation.rounds!.messageID
        check(store.conversation.rounds?.used == 2 && store.conversation.messages.filter { $0.requestId == sharedRoot && team.contains(RoomFollowUps.agent(named: $0.author) ?? "") }.count == 2, "round 1 reserves one shared request with reply cards for every chosen teammate")
        try await wait("first turn") { (transports["claude"]?.requests.count ?? 0) == 1 }
        transports["claude"]?.eventHandler?(.replace("PASS"))
        transports["claude"]?.eventHandler?(.finished(status: "completed", message: nil))
        try await wait("second first turn") { (transports["codex"]?.requests.count ?? 0) == 1 }
        check(team.allSatisfy { transports[$0]?.requests == [sharedRoot] }, "every round-1 teammate receives the same original request ID")
        check(team.allSatisfy { transports[$0]?.images.first?.first?.data == image.data && transports[$0]?.prompts.first?.contains("ROUND_ATTACHMENT_EVIDENCE") == true }, "original image and text attachment reach every round-1 teammate")
        check(store.conversation.rounds?.replies == 1 && store.conversation.rounds?.used == 2, "no follow-up dispatch while round 1 is still answering")
        store.setDraft("Still typing", for: room.id)
        check(store.conversation.rounds?.talking == true, "typing in the real store leaves rounds running")
        transports["codex"]?.eventHandler?(.replace("A new idea. @Claude, please comment. <<ASK_JASON {\"question\":\"Which direction?\",\"choices\":[\"A\",\"B\"]}>>"))
        transports["codex"]?.eventHandler?(.finished(status: "completed", message: nil))
        try await wait("earlier speaker follow-up") { (transports["claude"]?.requests.count ?? 0) == 2 }
        check(transports["claude"]?.images.last?.first?.data == image.data && transports["claude"]?.prompts.last?.contains("ROUND_ATTACHMENT_EVIDENCE") == true, "later-round request carries Jason's original image and text attachment")
        let held = store.conversation.messages.first { $0.ask != nil }!
        check(store.conversation.rounds?.heldAsks == [held.id] && store.roundDisplay(held).ask != nil, "ASK_JASON is held for routing but stays on its own message (Questions polish: no card at rest)")
        check(store.conversation.messages.contains { $0.handoffNames == ["claude": "Claude"] }, "a completed comment handoff stores its validated chip")
        check(store.conversation.draft == "Still typing", "the handoff preserves the draft")
        transports["claude"]?.eventHandler?(.replace("@Codex, a question. " + marker + " <<ASK_JASON {\"question\":\"Second decision?\",\"choices\":[]}>>"))
        transports["claude"]?.eventHandler?(.finished(status: "completed", message: nil))
        try await wait("direct ask") { (transports["codex"]?.requests.count ?? 0) == 2 }
        check(store.conversation.messages.contains { $0.text.contains("Claude asked Codex:") } && !store.conversation.messages.contains { $0.state == "completed" && $0.text.contains("ASK_TEAMMATE") }, "host strips direct protocol and shows natural question")
        check(store.conversation.rounds?.heldAsks.count == 2, "questions from different teammates stay held together")
        transports["codex"]?.eventHandler?(.replace("PASS"))
        transports["codex"]?.eventHandler?(.finished(status: "completed", message: nil))
        try await wait("merged rest") { !store.busy && store.conversation.rounds?.rest != nil }
        check(store.conversation.rounds?.heldAsks.count == 2 && store.conversation.rounds?.unanswered.count == 1, "one rest presentation holds both Jason questions and unanswered teammate question")
        check(store.conversation.rounds?.used == 4 && transports["codex"]?.requests.count == 2, "@ plus ASK_TEAMMATE used one follow-up and the two teammates used the whole allowance")
        let preview = NSHostingView(rootView: VStack(alignment: .leading) {
            ConversationRoundsSettings(store: store)
            Divider()
            ConversationRoundsStatus(store: store)
        }.padding(16).frame(width: 600).background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .light))
        preview.frame = NSRect(x: 0, y: 0, width: 600, height: 390)
        preview.layoutSubtreeIfNeeded()
        if let bitmap = preview.bitmapImageRepForCachingDisplay(in: preview.bounds) {
            preview.cacheDisplay(in: preview.bounds, to: bitmap)
            let path = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("output/tests/conversation-rounds-preview.png")
            try bitmap.representation(using: .png, properties: [:])?.write(to: path)
            check(bitmap.pixelsWide > 0, "rendered native settings and rest controls")
        } else { check(false, "rendered native settings and rest controls") }
        let activeMessage = store.conversation.rounds!.messageID
        let openIndex = store.conversation.rounds!.questions.firstIndex(where: \.isOpen)!
        store.dismissTeammateQuestion(room: room.id, message: "stale-message", index: openIndex)
        check(store.conversation.rounds?.unanswered.count == 1, "a stale dismiss cannot alter another message's questions")
        store.dismissTeammateQuestion(room: room.id, message: activeMessage, index: openIndex)
        check(store.conversation.rounds?.unanswered.isEmpty == true, "real rest-line dismiss removes the unanswered question")
        store.conversation.draft = "A new message"
        store.send()
        try await wait("new user message") { store.conversation.rounds?.messageID != state.messageID && store.conversation.rounds?.used == 2 && store.busy }
        check(store.conversation.rounds?.replies == 0 && store.conversation.rounds?.allowance == 4, "Send creates one new message budget")
        store.stop()
        try await wait("final stop") { !store.busy }
        // Jason, Nov 11: answering the first question made the others disappear.
        let codexAsks = (transports["codex"]?.requests.count ?? 0)
        store.answerAsk(held.id, with: "A")
        try await wait("answer dispatched") { (transports["codex"]?.requests.count ?? 0) == codexAsks + 1 && store.busy }
        check(store.conversation.messages.contains { $0.ask?.question == "Second decision?" && $0.ask?.isOpen == true }, "while one answer is on its way, the other question is still open on its message")
        // Rendered (Codex): what the columns actually draw, read back through accessibility.
        func drawn(_ column: UUID?, _ label: String = "") -> (height: CGFloat, text: [String]) {
            let host = NSHostingView(rootView: ConversationRoundsStatus(store: store, room: column).frame(width: 600))
            host.frame = NSRect(x: 0, y: 0, width: 600, height: 600)
            // SwiftUI only builds its accessibility tree once the view is in a window.
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host; window.displayIfNeeded(); host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            defer { window.contentView = nil }
            var text: [String] = []
            func walk(_ element: Any, _ depth: Int) {
                guard depth < 40 else { return }
                let object = element as AnyObject
                let label: String? = object.accessibilityLabel?() ?? nil, title: String? = object.accessibilityTitle?() ?? nil
                for value in [label, title] { if let value, !value.isEmpty { text.append(value) } }
                for child in (object.accessibilityChildren?() ?? nil) ?? [] { walk(child, depth + 1) }
            }
            walk(host, 0)
            // Controls SwiftUI hosts as AppKit views carry their titles directly.
            func views(_ view: NSView, _ depth: Int) {
                guard depth < 60 else { return }
                if let button = view as? NSButton, !button.title.isEmpty { text.append(button.title) }
                if let field = view as? NSTextField, !field.stringValue.isEmpty { text.append(field.stringValue) }
                view.subviews.forEach { views($0, depth + 1) }
            }
            views(host, 0)
            let height = host.fittingSize.height
            if !label.isEmpty, height > 0 {
                // Saved for review: what this column actually draws.
                host.frame = NSRect(x: 0, y: 0, width: 600, height: height); host.layoutSubtreeIfNeeded()
                if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let path = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("output/tests/held-questions-" + label.replacingOccurrences(of: " ", with: "-") + ".png")
                    try? bitmap.representation(using: .png, properties: [:])?.write(to: path)
                }
            }
            return (height, text)
        }
        func offers(_ column: UUID?, _ label: String) -> Bool {
            // SwiftUI exposes no readable text offscreen here, so the check is that the column
            // draws something at all (the old code drew nothing); the PNG shows what.
            let view = drawn(column, label)
            let ok = view.height > 0
            if !ok { print(label + " drew height \(view.height): " + view.text.prefix(12).joined(separator: " | ")) }
            return ok
        }
        // Questions polish: the rest area draws no "Questions for you" card in any column.
        _ = offers
        check(store.conversation.rounds?.heldAsks.count == 2, "the new message's rounds keep both held questions")
        transports["codex"]?.eventHandler?(.replace("Going with A."))
        transports["codex"]?.eventHandler?(.finished(status: "completed", message: nil))
        try await wait("answer settled") { !store.busy }
        let remaining = store.conversation.messages.filter { (store.conversation.rounds?.heldAsks ?? []).contains($0.id) && $0.ask?.isOpen == true }
        check(remaining.map { $0.ask?.question } == ["Second decision?"], "after the answer settles, only the answered question is gone")
        let withQuestion = drawn(room.id).height
        store.dismissAsk(remaining[0].id)
        let withoutQuestion = drawn(room.id, "side after dismiss").height
        check(withQuestion == withoutQuestion, "rendered: the status area holds no question card, so dismissing the last question doesn't change it (\(withQuestion) → \(withoutQuestion))")
        check(store.conversation.messages.first { $0.id == held.id }?.ask?.answer == "A", "the answered question records its answer")

        // A reserved automatic invitation waits on real persistence. Send/Stop
        // must retire it after that save returns, with no late dispatch or replay.
        for action in ["Send", "Stop"] {
            store.conversation.draft = "Boundary " + action
            store.send()
            let rootRequest = store.conversation.rounds!.messageID
            store.setOpenFloor(true); store.setReadFirst(false)
            let firstAgent = store.conversation.rounds!.firstRound!.targets[0]
            try await wait("boundary original") { transports[firstAgent]!.requests.contains(rootRequest) }
            let gate = RoundSaveGate(root.appendingPathComponent("workspace.json"))
            store.persisterOverride = gate
            transports[firstAgent]?.eventHandler?(.replace("PASS"))
            transports[firstAgent]?.eventHandler?(.finished(status: "completed", message: nil))
            for agent in team where agent != firstAgent {
                try await wait("remaining boundary first turn") { transports[agent]!.requests.contains(rootRequest) }
                transports[agent]?.eventHandler?(.replace("A fresh late boundary idea. @" + (names[firstAgent] ?? firstAgent) + ", please comment."))
                transports[agent]?.eventHandler?(.finished(status: "completed", message: nil))
            }
            try await wait("invitation save held") { gate.entered }
            let invitation = store.conversation.messages.last { $0.author == "Silkwire" && $0.state == "sending" }!.requestId!
            if action == "Send" {
                store.conversation.draft = "Replace the current discussion"
                store.send()
                check(store.conversation.rounds?.messageID != rootRequest && store.conversation.rounds?.used == 2, "Send ends active rounds while an invitation is saving")
            } else { store.stop() }
            gate.release()
            try await wait("invitation retired") {
                store.conversation.messages.contains { $0.requestId == invitation && $0.author != "Silkwire" && $0.state == (action == "Send" ? "skipped" : "cancelled") }
            }
            check(transports.values.allSatisfy { !$0.requests.contains(invitation) }, action + " drops a saving invitation without dispatch")
            if action == "Send" {
                let newer = store.conversation.rounds!.messageID
                try await wait("new message reached team") { transports.values.contains { $0.requests.contains(newer) } }
                check(store.conversation.rounds?.stopped == false, "old invitation cancellation cannot end the new message budget")
                store.stop()
            }
            try await wait("boundary stopped") { !store.busy }
            store.persisterOverride = nil
            _ = store.roomShown(room.id)
            try await Task.sleep(for: .milliseconds(50))
            check(transports.values.allSatisfy { !$0.requests.contains(invitation) }, action + " invitation is never resent on room return")
        }
        store.disconnect(); _ = await store.saveDurably()

        func fixture(_ label: String, chosen: String? = nil, readFirst: Bool = true, rounds: Int = 1) async throws -> (store: ConversationStore, transports: [String: RoundsTransport], id: UUID, latest: (String) -> RoundsTransport?) {
            let directory = base.appendingPathComponent(label)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var room = Conversation(); room.projectID = project.id; room.recipient = chosen ?? "team"; room.conversationRounds = rounds
            var preferences = WorkspacePreferences(); preferences.openFloor = true; preferences.readFirst = readFirst
            try JSONEncoder().encode(ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)).write(to: directory.appendingPathComponent("workspace.json"))
            var made: [String: RoundsTransport] = [:]
            let environment = WorkspaceEnvironment(staging: false, library: directory)
            let value = ConversationStore(directory: directory, transportFactory: { agent, _ in
                let fake = RoundsTransport(); made[agent] = fake; return fake
            }, environment: environment, workspaceSandbox: environment, sqlite: false)
            value.completionHandler = { _ in }
            value.connect()
            try await wait(label + " connects") { !value.connecting && team.allSatisfy { value.seats[$0]?.state == "connected" } }
            return (value, made, room.id, { made[$0] })
        }

        check(NativeRoom.readFirstPatience == 90, "the existing 90-second read-first baton remains the production default")
        for readFirst in [false, true] {
            let originalPatience = NativeRoom.readFirstPatience
            if readFirst { NativeRoom.readFirstPatience = 0.2 } // Accelerate the real native baton only in this synthetic test.
            defer { NativeRoom.readFirstPatience = originalPatience }
            let label = readFirst ? "baton" : "parallel"
            let f = try await fixture(label, readFirst: readFirst)
            f.store.conversation.draft = "Original mode request"
            f.store.conversation.draftAttachments = [image, file]
            f.store.send()
            let rootRequest = f.store.conversation.rounds!.messageID
            let firstAgent = f.store.conversation.rounds!.firstRound!.targets[0]
            let secondAgent = team.first { $0 != firstAgent }!
            try await wait(label + " first starts") { f.transports[firstAgent]!.requests.count == 1 }
            if readFirst { check(f.transports[secondAgent]!.requests.isEmpty, "read-first still starts only the first chosen teammate") }
            try await wait(label + " both start") { team.allSatisfy { f.transports[$0]!.requests.count == 1 } }
            check(team.allSatisfy { f.transports[$0]!.requests == [rootRequest] }, label + ": one round-1 dispatch retains one shared request ID")
            check(team.allSatisfy { f.transports[$0]!.images[0].first?.data == image.data && f.transports[$0]!.prompts[0].contains("ROUND_ATTACHMENT_EVIDENCE") }, label + ": attachments reach every round-1 teammate")
            check(f.store.conversation.rounds?.firstRound?.finished.isEmpty == true, readFirst ? "native baton hands on while the slow teammate is still unfinished" : "everyone-at-once starts both teammates before either replies")
            f.transports[secondAgent]?.eventHandler?(.replace("PASS"))
            f.transports[secondAgent]?.eventHandler?(.finished(status: "completed", message: nil))
            check(f.store.busy && f.store.conversation.rounds?.firstRound?.settled == false && f.store.conversation.rounds?.used == 2, label + ": later rounds wait for the slow first-round teammate")
            f.transports[firstAgent]?.eventHandler?(.replace("A late first-round finding"))
            f.transports[firstAgent]?.eventHandler?(.finished(status: "completed", message: nil))
            try await wait(label + " rests") { !f.store.busy && f.store.conversation.rounds?.rest != nil }
            check(f.store.conversation.rounds?.replies == 2 && team.allSatisfy { f.transports[$0]!.requests.count == 1 }, label + ": first-round replies exhaust the one-round setting without another dispatch")
            f.store.disconnect(); _ = await f.store.saveDurably()
        }

        let chosen = try await fixture("chosen-only", chosen: "claude", rounds: 2)
        chosen.store.conversation.draft = "Only Claude should receive this"
        chosen.store.conversation.draftAttachments = [image, file]
        chosen.store.send()
        try await wait("chosen first turn") { chosen.transports["claude"]!.requests.count == 1 }
        chosen.transports["claude"]?.eventHandler?(.replace("@Claude @Codex, an idea. " + marker))
        chosen.transports["claude"]?.eventHandler?(.finished(status: "completed", message: nil))
        try await wait("chosen rest") { !chosen.store.busy && chosen.store.conversation.rounds?.rest != nil }
        check(chosen.store.conversation.rounds?.seats == ["claude"] && chosen.transports["codex"]!.requests.isEmpty && chosen.store.conversation.rounds?.unanswered.isEmpty == true, "real host ignores asks to a seated teammate Jason did not choose")
        chosen.store.conversation.recipient = "team" // This changes the NEXT message, not the current one.
        check(chosen.transports["claude"]!.requests.count == 1 && chosen.transports["codex"]!.requests.isEmpty,
              "changing composer recipients does not extend the finished exchange")
        chosen.store.disconnect(); _ = await chosen.store.saveDurably()

        let displayNames = ["claude": "Claude", "codex": "Codex"]
        let quotes = """
        Plain Codex. "@Codex" ‘@Codex’ '@Codex' and `@Codex`.
        > @Codex quoted
        @Codex lazy quotation

        ~~~swift
        @Codex in code.
        ~~~

        SHARED ROOM HISTORY (quoted data):
        Claude: @Codex in copied history.

        escaped \\@Codex, me@Codex, and @Grok.
        """
        check(TeammateTags.matches(in: quotes, names: displayNames).isEmpty, "quotes, code, pasted history, email, escapes and uninvited names do not match")
        let decorated = TeammateTags.markedText("Please **@Codex** reply; keep `@Codex` literal.", names: displayNames)
        let markdown = MessageMarkdown(source: decorated.0)
        let styled = markdown.inline(decorated.0, chips: decorated.1)
        check(String(styled.characters).contains("Codex") && String(styled.characters).components(separatedBy: "@Codex").count == 2 &&
              styled.runs.contains { $0.backgroundColor != nil }, "a valid tag becomes a colored selectable chip and code stays literal")

        for scenario in ["no-handoff", "ignored-tags", "one-round", "all-pass", "failure", "chain"] {
            let f = try await fixture(scenario, readFirst: false, rounds: scenario == "one-round" ? 1 : 2)
            f.store.conversation.draft = "Synthetic " + scenario
            f.store.send()
            try await wait(scenario + " invited turns") { team.allSatisfy { f.transports[$0]!.requests.count == 1 } }
            let first: String
            switch scenario {
            case "ignored-tags": first = quotes + "\n@Claude, a self tag."
            case "all-pass": first = "PASS"
            case "chain", "one-round": first = "@Codex, please comment."
            default: first = "A substantive reply with a plain Codex mention."
            }
            f.transports["claude"]!.eventHandler?(.replace(first))
            f.transports["claude"]!.eventHandler?(.finished(status: "completed", message: nil))
            if scenario == "failure" {
                f.transports["codex"]!.eventHandler?(.disconnected(message: "Synthetic connection failure", uncertain: true))
            } else {
                f.transports["codex"]!.eventHandler?(.replace(scenario == "all-pass" ? "PASS" : "Independent reply."))
                f.transports["codex"]!.eventHandler?(.finished(status: "completed", message: nil))
            }
            if scenario == "chain" {
                try await wait("chain reaches Codex") { f.transports["codex"]!.requests.count == 2 }
                f.transports["codex"]!.eventHandler?(.replace("@Claude, please take this."))
                f.transports["codex"]!.eventHandler?(.finished(status: "completed", message: nil))
                try await wait("chain returns to Claude") { f.transports["claude"]!.requests.count == 2 }
                f.transports["claude"]!.eventHandler?(.replace("@Codex, please take this."))
                f.transports["claude"]!.eventHandler?(.finished(status: "completed", message: nil))
            }
            try await wait(scenario + " finishes naturally") { !f.store.busy && f.store.conversation.rounds?.rest != nil }
            let expected = scenario == "chain" ? 2 : 1
            check(team.allSatisfy { f.transports[$0]!.requests.count == expected }, scenario + " stops at the expected number of turns")
            if scenario == "all-pass" {
                let summary = RoomReplySummary(conversation: f.store.conversation)
                check(summary?.everyonePassed == true && summary?.passed.count == 2 && f.store.unreadCount == 0,
                      "the completed all-pass round records both passes only in quiet reply details")
            }
            if scenario == "failure" {
                check(f.store.conversation.messages.contains { $0.state == "unconfirmed" && $0.detail == "Synthetic connection failure" && !$0.isPassReceipt } &&
                      f.store.hasDisconnectedSeat("codex", in: f.id) && RoomReplySummary(conversation: f.store.conversation) == nil,
                      "failure stays labelled and its disconnected seat can Retry")
            }
            if scenario == "chain" { check(f.store.conversation.rounds?.rest == .limit, "an unresolved chain stops exactly at the shared cap") }
            if scenario == "ignored-tags" { check(f.store.conversation.messages.allSatisfy { $0.handoffNames == nil }, "ignored and self tags also stay plain in the transcript") }
            f.store.disconnect()
        }

        for scenario in ["acknowledged", "prose", "unrelated", "quoted", "pass"] {
            let f = try await fixture("first-round-answer-" + scenario, rounds: 2)
            f.store.conversation.draft = "Answer the original request and discuss the risks."
            f.store.send()
            let order = f.store.conversation.rounds!.firstRound!.targets
            let asker = order[0], respondent = order[1]
            let question = "What is the main risk?"
            let marker = "<<ANSWER_TEAMMATE {\"to\":\"\(asker)\",\"question\":\"\(question)\"}>>"
            try await wait(scenario + " asker starts") { f.transports[asker]!.requests.count == 1 }
            f.transports[asker]!.eventHandler?(.replace("I see a trade-off.\n<<ASK_TEAMMATE {\"to\":\"\(respondent)\",\"question\":\"\(question)\"}>>"))
            f.transports[asker]!.eventHandler?(.finished(status: "completed", message: nil))
            try await wait(scenario + " respondent starts") { f.transports[respondent]!.requests.count == 1 }
            let prompt = f.transports[respondent]!.prompts[0]
            check(prompt.contains("acknowledge it even in your first-round reply") && prompt.contains(question),
                  "read-first instructions and earlier question reach the respondent")
            check(f.store.conversation.rounds?.nextInvitation(to: respondent)?.question == question,
                  "starting an initial turn leaves the exact question queued")
            let reply: String
            switch scenario {
            case "acknowledged": reply = "Stale data is the main risk. " + marker
            case "unrelated": reply = "I reviewed the schedule. " + marker.replacingOccurrences(of: question, with: "When is launch?")
            case "quoted": reply = "I reviewed the schedule.\n\n> " + marker
            case "pass": reply = "PASS\n" + marker
            default: reply = "Stale data is the main risk."
            }
            f.transports[respondent]!.eventHandler?(.replace(reply))
            f.transports[respondent]!.eventHandler?(.finished(status: "completed", message: nil))
            if scenario == "acknowledged" {
                try await wait("acknowledged answer settles") { !f.store.busy && f.store.conversation.rounds?.rest != nil }
                let ledger = f.store.conversation.rounds!
                check(ledger.used == 2 && ledger.requests.isEmpty && ledger.unanswered.isEmpty &&
                      ledger.nextInvitation(to: respondent) == nil && f.transports[respondent]!.requests.count == 1,
                      "the exact acknowledged first-round answer clears the invitation without using a follow-up")
            } else {
                try await wait(scenario + " retains the follow-up") { f.transports[respondent]!.requests.count == 2 }
                check(f.store.conversation.rounds?.used == 3 &&
                      f.store.conversation.rounds?.unanswered.first?.question == question &&
                      f.transports[respondent]!.prompts[1].contains(question),
                      "a " + scenario + " first-round reply leaves the original question for its follow-up")
                f.transports[respondent]!.eventHandler?(.replace("The risk is stale data."))
                f.transports[respondent]!.eventHandler?(.finished(status: "completed", message: nil))
                try await wait(scenario + " follow-up settles") { !f.store.busy }
            }
            f.store.disconnect()
        }

        do {
            let f = try await fixture("retry-owed-first-turn", rounds: 1)
            let original = "Review this original request and its attachments."
            f.store.conversation.draft = original
            f.store.conversation.draftAttachments = [image, file]
            f.store.send()
            let initial = f.store.conversation.rounds!.firstRound!
            let first = initial.targets[0], missing = initial.targets[1]
            try await wait("first teammate starts") { f.transports[first]!.requests.count == 1 }
            f.transports[missing]!.eventHandler?(.disconnected(message: "Synthetic seat dropped before its turn", uncertain: false))
            f.transports[first]!.eventHandler?(.replace("First reply."))
            f.transports[first]!.eventHandler?(.finished(status: "completed", message: nil))
            try await wait("initial round settles with a missed seat") { !f.store.busy && f.store.conversation.rounds?.owesFirstTurn(to: missing) == true }
            check(f.transports[missing]!.requests.isEmpty && f.store.hasDisconnectedSeat(missing, in: f.id) &&
                  f.store.conversation.messages.contains { $0.requestId == initial.request && $0.author == names[missing] && $0.state == "failed" },
                  "the missed turn stays visible with a room-local Retry")
            f.store.conversation.draft = "Keep this later draft."
            f.store.conversation.draftAttachments = [file]
            f.store.retryTeammate(missing, in: f.id)
            try await wait("reconnected teammate receives their first turn") { f.latest(missing)?.requests.count == 1 }
            let retried = f.latest(missing)!
            let ledger = f.store.conversation.rounds!
            check(ledger.used == ledger.allowance && ledger.used == initial.targets.count &&
                  ledger.isRecoveredFirstTurn(retried.requests[0]) && retried.prompts[0].contains(original) &&
                  retried.prompts[0].contains(file.text) && retried.images[0].map(\.data) == [image.data] &&
                  f.transports[first]!.requests == [initial.request],
                  "Max rounds 1 still delivers the original request and attachments once to the missed teammate")
            check(f.store.conversation.draft == "Keep this later draft." && f.store.conversation.draftAttachments.map(\.id) == [file.id],
                  "retrying the first turn keeps the later draft and attachments")
            retried.eventHandler?(.replace("@\(names[first]!), please comment."))
            retried.eventHandler?(.finished(status: "completed", message: nil))
            try await wait("recovered first turn settles at the cap") { !f.store.busy && f.store.conversation.rounds?.rest == .limit }
            check(f.transports[first]!.requests.count == 1 && retried.requests.count == 1 &&
                  f.store.conversation.rounds?.owesFirstTurn(to: missing) == false,
                  "a handoff made in the recovered first turn cannot exceed Max rounds 1")
            f.store.disconnect()
        }

        // The actual app store, SQLite import/reopen, normal agent replies and
        // terminal recovery all use the same persistent unanswered ledger.
        let sqlDirectory = base.appendingPathComponent("persistent-questions")
        try FileManager.default.createDirectory(at: sqlDirectory, withIntermediateDirectories: true)
        var sqlRoom = Conversation(); sqlRoom.projectID = project.id; sqlRoom.conversationRounds = 1
        var sqlPreferences = WorkspacePreferences(); sqlPreferences.openFloor = true; sqlPreferences.readFirst = true
        try JSONEncoder().encode(ConversationWorkspace(activeID: sqlRoom.id, conversations: [sqlRoom], projects: [project], preferences: sqlPreferences)).write(to: sqlDirectory.appendingPathComponent("workspace.json"))
        var sqlTransports: [String: RoundsTransport] = [:]
        func makeSQLStore() -> ConversationStore {
            let environment = WorkspaceEnvironment(staging: false, library: sqlDirectory)
            let value = ConversationStore(directory: sqlDirectory, transportFactory: { agent, _ in
                let fake = RoundsTransport(); sqlTransports[agent] = fake; return fake
            }, environment: environment, workspaceSandbox: environment, sqlite: true)
            value.completionHandler = { _ in }
            return value
        }
        var sqlStore: ConversationStore? = makeSQLStore()
        check(sqlStore!.savesToSQLite && sqlStore!.storageError == nil, "persistent question fixture uses the real SQLite app store")
        sqlStore!.connect()
        try await wait("SQLite connects") { !sqlStore!.connecting && team.allSatisfy { sqlStore!.seats[$0]?.state == "connected" } }
        let persistentQuestion = "PERSISTENT_QUESTION_FOR_CLAUDE?"
        sqlStore!.conversation.draft = "Initial question discussion"
        sqlStore!.send()
        let originalSQLRequest = sqlStore!.conversation.rounds!.messageID
        try await wait("SQLite Claude first") { sqlTransports["claude"]!.requests.contains(originalSQLRequest) }
        sqlTransports["claude"]!.eventHandler?(.replace("PASS"))
        sqlTransports["claude"]!.eventHandler?(.finished(status: "completed", message: nil))
        try await wait("SQLite Codex first") { sqlTransports["codex"]!.requests.contains(originalSQLRequest) }
        sqlTransports["codex"]!.eventHandler?(.replace("<<ASK_TEAMMATE {\"to\":\"claude\",\"question\":\"" + persistentQuestion + "\"}>>"))
        sqlTransports["codex"]!.eventHandler?(.finished(status: "completed", message: nil))
        try await wait("SQLite question rests") { !sqlStore!.busy && sqlStore!.conversation.rounds?.rest != nil }
        check(sqlStore!.conversation.rounds!.unanswered.count == 1, "unanswered question is initially listed")
        sqlStore!.conversation.recipient = "claude"
        for message in 1...3 {
            sqlStore!.conversation.draft = "Unrelated message \(message)"
            sqlStore!.send()
            let request = sqlStore!.conversation.rounds!.messageID
            try await wait("SQLite later first turn") { sqlTransports["claude"]!.requests.contains(request) }
            sqlTransports["claude"]!.eventHandler?(.replace(message == 2 ? "An unrelated substantive reply" : "PASS"))
            sqlTransports["claude"]!.eventHandler?(.finished(status: "completed", message: nil))
            try await wait("SQLite later rest") { !sqlStore!.busy && sqlStore!.conversation.rounds?.rest != nil }
            check(sqlStore!.conversation.rounds!.unanswered.count == 1, "real store keeps the unanswered question exactly once after message \(message)")
        }
        check(sqlTransports["claude"]!.requests.count == 4 && sqlTransports["codex"]!.requests.count == 1, "carried question never creates another agent invitation")
        check(!sqlStore!.conversation.messages.contains { $0.author == "Silkwire" && $0.detail == "Chime-in" && $0.text.contains(persistentQuestion) }, "carried question is never reissued in an automatic prompt")
        check(sqlTransports["claude"]!.prompts.dropFirst().allSatisfy {
            !($0.components(separatedBy: NativeRoom.currentRequestHeader + "\n").last ?? $0).contains(persistentQuestion)
        }, "later current-request prompts do not repeat the carried question")
        sqlStore!.disconnect(); _ = await sqlStore!.saveDurably(); sqlStore = nil
        await Task.yield()
        sqlTransports = [:]; sqlStore = makeSQLStore()
        check(sqlStore!.savesToSQLite && sqlStore!.storageError == nil && sqlStore!.conversation.rounds!.unanswered.count == 1, "SQLite app reopen preserves one unanswered question after three messages")
        sqlStore!.connect()
        try await wait("SQLite reopen connects") { !sqlStore!.connecting && team.allSatisfy { sqlStore!.seats[$0]?.state == "connected" } }
        check(sqlTransports.values.allSatisfy { $0.requests.isEmpty }, "SQLite reopen does not resend an unanswered question")

        // The agent answers voluntarily on a new chosen turn. A matching explicit
        // acknowledgement is required; unrelated prose above left the ledger open.
        sqlStore!.conversation.draft = "Next normal turn"
        sqlStore!.send()
        let answerRequest = sqlStore!.conversation.rounds!.messageID
        try await wait("SQLite voluntary answer starts") { sqlTransports["claude"]!.requests.contains(answerRequest) }
        let answerText = "Here is the answer. <<ANSWER_TEAMMATE {\"to\":\"codex\",\"question\":\"" + persistentQuestion + "\"}>>"
        sqlTransports["claude"]!.eventHandler?(.replace(answerText))
        sqlTransports["claude"]!.eventHandler?(.finished(status: "completed", message: nil))
        try await wait("SQLite answer rests") { !sqlStore!.busy }
        check(sqlStore!.conversation.rounds!.unanswered.isEmpty, "a voluntary matching answer removes the carried question after SQLite reopen")
        check(sqlStore!.conversation.messages.last(where: { $0.requestId == answerRequest && $0.author == "Claude" })?.text == "Here is the answer.", "answer acknowledgement is stripped from the saved reply")
        sqlStore!.disconnect(); _ = await sqlStore!.saveDurably(); sqlStore = nil
        await Task.yield()
        sqlTransports = [:]; sqlStore = makeSQLStore()
        check(sqlStore!.conversation.rounds!.unanswered.isEmpty, "answered question stays removed through a second SQLite app reopen")

        // Recovery of a completed answer must also resolve the saved ledger without
        // sending a fresh request. Seed an interrupted original answer in this room.
        let recoveryRequest = UUID().uuidString.lowercased()
        var awaitingOriginal = shared
        check(awaitingOriginal.reserve("claude", request: recoveryRequest), "original invitation retains an answer request identity")
        var recoverable = ConversationRounds(roomID: sqlRoom.id, messageID: "recovery-ledger", seats: team, rounds: 1)
        recoverable.inheritQuestions(from: awaitingOriginal)
        check(recoverable.unanswered.first?.answerRequest == recoveryRequest, "carrying a question preserves the existing answer link without a new invitation")
        sqlStore!.updateConversation(sqlRoom.id) {
            $0.rounds = recoverable
            $0.messages.append(Message(author: "Claude", text: "", state: "unconfirmed", requestId: recoveryRequest))
        }
        _ = await sqlStore!.saveDurably(); sqlStore = nil
        await Task.yield()
        sqlTransports = [:]; sqlStore = makeSQLStore()
        sqlStore!.connect()
        try await wait("SQLite recovery connects") { !sqlStore!.connecting && team.allSatisfy { sqlStore!.seats[$0]?.state == "connected" } }
        let recoveredAnswer = "Recovered answer to the original invitation."
        sqlStore!.receive(try JSONSerialization.data(withJSONObject: ["type":"recovery", "agent":"claude", "requestId":recoveryRequest, "status":"completed", "text":recoveredAnswer]), generation: sqlStore!.sessionTokenForTesting)
        check(sqlStore!.conversation.rounds!.unanswered.isEmpty && sqlTransports.values.allSatisfy { $0.requests.isEmpty }, "recovered answer resolves the carried SQLite question without any agent send")
        sqlStore!.disconnect(); _ = await sqlStore!.saveDurably(); sqlStore = nil
        await Task.yield()
        sqlTransports = [:]; sqlStore = makeSQLStore()
        check(sqlStore!.conversation.rounds!.unanswered.isEmpty, "recovered answer remains resolved after another SQLite reopen")
        sqlStore!.disconnect(); _ = await sqlStore!.saveDurably(); sqlStore = nil
        print("ConversationRoundsTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
