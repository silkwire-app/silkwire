import Foundation
import AppKit
import Darwin

// grok-stay-connected (Dec 2). Real ConversationStore, NativeRoom and NativeGrokTransport, with the
// scripted Grok Build (Tests/Fixtures/grok_helper.py) under its own sandbox, and a scripted Claude.
// Synthetic library only: no sign-in, no live Grok session, no provider. Written to compile on
// e704ee2 as well, so the base run fails on behaviour, not on missing names.
//
// a. A built-in tool Grok asks for (and one he doesn't have) is refused back to him as a tool
//    error; his reply finishes normally; the same helper and session answer the next room handoff
//    with no reconnect; nothing is resent.
// b. The channel is actually gone: Reconnect is offered, nothing is resent, and the reply, the
//    handoff line, the seat and the footer all say disconnected for that attempt.
// c. A tool Grok starts without asking is stopped; Grok stays connected and the next message works.
//    Copy timing still works for these replies.
// grok-stay-connected-2 (CC2, Dec 2) adds, one scenario per path a tool notice can take:
// e. a permission request with no Reject choice: answered Cancelled, which ends his turn; every
//    status line says Silkwire cancelled Grok's turn, never that he was refused and carries on.
// f. a client call (terminal/create): answered with an error; the reply continues, same session.
// g. a bare path as the tool's title, started without asking and then reported failed: logged
//    and shown only as "unrecognized tool"; nothing says the tool didn't run.
// h. other "went ahead" statuses (completed, unknown): the reply ends and says only what the
//    helper reported; the unknown status is never echoed.
// i. a tool reported running between turns: the seat disconnects (Reconnect), and says why.
// Every status line is collected (activities) and checked for claims Silkwire can't know.
// grok-builtin-tools-off-1 (Dec 13): every line names the tool in plain words and its outcome, and
// says "blocked" only where the call demonstrably never ran: a client call (only Silkwire could run
// it), a refused permission the helper then reports failed, or a turn Silkwire cancelled while the
// call waited for approval. A call the helper fails on its own is only "reported that it failed",
// even in a session Grok reported offers no tool (review fix, Dec 13).

@MainActor final class StayClaude: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    var delay: Duration = .milliseconds(5)
    var reply: (String) -> String = { _ in "Agreed." }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        let answer = reply(text), wait = delay
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: wait)
            self?.eventHandler?(.delta(answer)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

@main struct GrokStayConnectedTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let old = GrokSeat.current, oldBrief = AgentBriefing.folderOverride
        #if SILKWIRE_TEST_HARNESS
        let oldTurnLibrary = GrokTurnLog.libraryForTesting
        defer { GrokTurnLog.libraryForTesting = oldTurnLibrary }
        #endif
        defer { GrokSeat.activate(old); AgentBriefing.folderOverride = oldBrief }
        let root = try NativeTemporaryDirectory.createWorkspace()
        await GrokLiveSessionTests_preflight(root)
        AgentBriefing.folderOverride = root.appendingPathComponent("AboutYou")
        ConnectionLog.folderOverride = root.appendingPathComponent("Diagnostics")
        let python = ProviderPaths.firstExecutable(["/opt/homebrew/bin/python3", "/usr/bin/python3"])!
        var failures: [String] = [], checks = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; print((ok ? "PASS " : "FAIL ") + label); if !ok { failures.append(label) } }

        /// One fresh synthetic library, helper folder and store per scenario.
        @MainActor final class Scene {
            let peer: URL, library: URL, store: ConversationStore, claude: StayClaude, room: UUID
            var seatStates: [String] = []
            var footers: [String] = []
            /// Every status line shown under Grok's seat during the scene.
            var activities: [String] = []
            /// Diagnostics/connections.log lines at the start of this scene (one shared log).
            var logStart = 0
            init(peer: URL, library: URL, store: ConversationStore, claude: StayClaude, room: UUID) { self.peer = peer; self.library = library; self.store = store; self.claude = claude; self.room = room }
            func methods() -> [[String: Any]] {
                ((try? String(contentsOf: peer.appendingPathComponent("methods.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n")
                    .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
            }
            func prompts() -> [String] {
                ((try? String(contentsOf: peer.appendingPathComponent("prompts.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { try? JSONDecoder().decode(String.self, from: Data($0.utf8)) }
            }
            func count(_ method: String) -> Int { methods().filter { $0["method"] as? String == method }.count }
            var launches: Int { count("launch") }
            var promptPIDs: [Int] { methods().filter { $0["method"] as? String == "session/prompt" }.compactMap { $0["pid"] as? Int } }
            var promptSessions: [String] { methods().filter { $0["method"] as? String == "prompt" }.compactMap { $0["session"] as? String } }
            func mode(_ name: String) throws { try name.write(to: peer.appendingPathComponent("mode"), atomically: true, encoding: .utf8) }
            /// The three status lines, read the way the app reads them.
            func footer() -> String {
                let state = store.columnState(room)
                return RoomReplyingLine.text(busy: state?.busy ?? store.busy, replying: RoomReplyingLine.replying(in: store.conversation.messages), stopping: state?.stopping ?? false) ?? "(silent)"
            }
            func grokReply(_ request: String) -> Message? { store.conversation.messages.last { $0.author == "Grok" && $0.requestId == request } }
            func handoffLines() -> [String] { store.conversation.messages.compactMap { m in (m.missedHandoffs ?? []).isEmpty ? nil : m.author + ": " + MissedHandoffsLine.summary(m.missedHandoffs ?? []) } }
            func lastJasonRequest() -> String? { store.conversation.messages.last { $0.author == ReplyScroll.userAuthor }?.requestId }
            func sample() {
                let seat = store.seats["grok"]?.state ?? "none"
                if seatStates.last != seat { seatStates.append(seat) }
                let line = footer()
                if footers.last != line { footers.append(line) }
                if let activity = store.seats["grok"]?.activity, !activity.isEmpty, activities.last != activity { activities.append(activity) }
            }
            func log() -> [String] {
                let all = ((try? String(contentsOf: ConnectionLog.url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
                return Array(all.dropFirst(logStart))
            }
            func toolLog() -> [String] { log().filter { $0.contains(" tool-") } }
            /// The helper pauses after its tool step until released, so the line can be read.
            func holdAfterTool() throws { try Data().write(to: peer.appendingPathComponent("hold-after-tool")) }
            /// Waits for Grok's seat to show `line`, then lets the helper go on. False if it never did.
            func seesActivity(_ line: String, seconds: Double = 8) async -> Bool {
                let end = Date().addingTimeInterval(seconds)
                var seen = false
                while Date() < end { sample(); if activities.contains(line) { seen = true; break }; try? await Task.sleep(for: .milliseconds(5)) }
                try? Data().write(to: peer.appendingPathComponent("release-after-tool"))
                return seen
            }
            func wait(_ label: String, seconds: Double = 25, _ predicate: () -> Bool) async throws {
                let end = Date().addingTimeInterval(seconds)
                while !predicate() {
                    sample()
                    guard Date() < end else {
                        for m in store.conversation.messages.suffix(8) { print("   DUMP \(m.author) [\(m.state)] \(m.detail ?? "") :: \(m.text.prefix(80).replacingOccurrences(of: "\n", with: " "))") }
                        print("   DUMP seat=\(store.seats["grok"]?.state ?? "?") busy=\(store.busy) status=\(store.status) footer=\(footer())")
                        throw nativeFailure("Timed out: " + label)
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
                sample()
            }
            func send(_ text: String, to recipients: String) { store.conversation.recipient = recipients; store.conversation.draft = text; store.send() }
        }
        var sceneNumber = 0
        func scene(_ mode: String) async throws -> Scene {
            sceneNumber += 1
            let base = root.appendingPathComponent("scene-\(sceneNumber)")
            let peer = base.appendingPathComponent("peer"), library = base.appendingPathComponent("library")
            for dir in [peer, library] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
            let helper = peer.appendingPathComponent("grok")
            try String(contentsOfFile: "Tests/Fixtures/grok_helper.py", encoding: .utf8).replacingOccurrences(of: "#!PYTHON_FIXTURE", with: "#!" + python).write(to: helper, atomically: true, encoding: .utf8)
            chmod(helper.path, 0o700)
            try mode.write(to: peer.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
            #if SILKWIRE_TEST_HARNESS
            GrokTurnLog.libraryForTesting = library
            #endif
            let config = try GrokHelperConfiguration.fixture(executable: helper.path, root: peer)
            var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"
            var project = Project(); project.name = "Synthetic stay-connected"; project.participants = ["claude", "grok"]
            var room = Conversation(); room.projectID = project.id; room.title = "Collaboration"; room.recipient = "claude,grok"
            try JSONEncoder().encode(ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))
            let claude = StayClaude()
            let store = ConversationStore(directory: library, transportFactory: { agent, _ in
                if agent == "grok" { return NativeGrokTransport(configuration: config) }
                if agent == "claude" { return claude }
                return UnavailableRemoteTestTransport(agent: agent)
            }, sqlite: false)
            let made = Scene(peer: peer, library: library, store: store, claude: claude, room: room.id)
            made.logStart = ((try? String(contentsOf: ConnectionLog.url, encoding: .utf8)) ?? "").split(separator: "\n").count
            await store.start()
            try await made.wait("room connects") { !store.connecting && store.seats["grok"]?.state == "connected" && store.seats["claude"]?.state == "connected" }
            return made
        }
        let handed = "handed you the floor"

        // a. Refused tools. Grok asks for run_terminal_command (permission), and separately reaches
        // for a tool he doesn't have. Claude's reply hands the floor to Grok.
        for (mode, tool) in [("tool-permission", "run_terminal_command"), ("tool-unknown", "mystery_tool")] {
            print("\n== a. \(mode): \(tool)")
            let s = try await scene(mode)
            s.claude.delay = .milliseconds(1500)   // Claude finishes after Grok's tool step
            s.claude.reply = { $0.contains(handed) ? "Noted." : "Over to you, @Grok — what do you make of it?" }
            let ask = "Please look at the dock spacing (stay-connected \(mode))."
            try s.holdAfterTool()
            s.send(ask, to: "claude,grok")
            // The fixture holds right after the tool step until the line is seen: for a permission
            // request that is the refusal; "blocked" follows once the helper reports the call failed
            // (checked in the tool log below, since the status line moves on at once).
            let expectedLine = mode == "tool-permission"
                ? "Grok tried to run a terminal command. Silkwire refused permission; his reply is still going."
                : "Grok tried to use a built-in tool Silkwire doesn't recognize. Grok's helper reported that it failed. Silkwire didn't approve it and can't tell whether it started."
            let sawLine = await s.seesActivity(expectedLine)
            guard let first = s.lastJasonRequest() else { check(false, "a. \(mode): message sent"); continue }
            do {
                try await s.wait("\(mode): first reply settles") { s.grokReply(first).map { $0.state != "streaming" && $0.state != "queued" && $0.state != "sending" } == true }
                try await s.wait("\(mode): the handoff reaches Grok or is refused", seconds: 20) {
                    !s.store.busy && (s.prompts().contains { $0.contains(handed) } || !s.handoffLines().isEmpty)
                }
                try await s.wait("\(mode): handoff reply settles", seconds: 20) { !s.store.busy }
            } catch { check(false, "a. \(mode): \(error.localizedDescription)") }
            let reply = s.grokReply(first)
            print("   Grok reply [\(reply?.state ?? "none")] detail=\(reply?.detail ?? "") text=\(reply?.text.prefix(80) ?? "")")
            print("   seat states \(s.seatStates); footers \(s.footers); handoff lines \(s.handoffLines())")
            if mode == "tool-permission" {
                let answer = s.methods().first { $0["method"] as? String == "permission-answer" }
                check(answer?["outcome"] as? String == "selected" && answer?["option"] as? String == "reject-once",
                      "a. \(tool): Silkwire refuses the tool with the reject option, not a turn cancel (answer: \(answer?["outcome"] ?? "none") \(answer?["option"] ?? ""))")
            }
            check(s.count("tool-refused") == 1, "a. \(tool): the helper recorded the tool as refused")
            check(reply?.state == "completed" && reply?.text.contains("Synthetic Grok reply") == true, "a. \(tool): Grok's reply finishes normally (\(reply?.state ?? "none"))")
            check(!s.seatStates.contains("disconnected"), "a. \(tool): the seat never showed disconnected (\(s.seatStates))")
            let handoffs = s.prompts().filter { $0.contains(handed) }
            check(handoffs.count == 1, "a. \(tool): Claude's handoff reached Grok once (\(handoffs.count))")
            check(s.handoffLines().isEmpty, "a. \(tool): no \"Didn't reach\" line (\(s.handoffLines()))")
            check(s.launches == 1 && Set(s.promptPIDs).count == 1 && s.promptPIDs.count == 2, "a. \(tool): the same helper process answered both (launches \(s.launches), prompt pids \(s.promptPIDs))")
            check(s.count("session-opened") == 1 && s.promptSessions.count == 2 && Set(s.promptSessions).count == 1, "a. \(tool): the same session answered the handoff (opened \(s.count("session-opened")), sessions \(Set(s.promptSessions)))")
            check(s.prompts().count == 2 && s.prompts().first?.contains(ask) == true, "a. \(tool): Grok got exactly two prompts, Jason's message then the handoff; nothing was resent (\(s.prompts().count))")
            check(s.footer() == "(silent)", "a. \(tool): footer is silent once everything settled (\(s.footer()))")
            // grok-stay-connected-2: status lines and log say only what Silkwire did or heard.
            print("   activities \(s.activities); tool log \(s.toolLog())")
            check(!s.activities.contains { $0.contains("didn't run") || $0.contains("carries on") }, "a. \(tool): no status line claims the tool didn't run or that Grok carries on (\(s.activities))")
            if mode == "tool-permission" {
                check(sawLine, "a. \(tool): first the status line says Silkwire refused permission and the reply is still going (\(s.activities))")
                check(s.toolLog().contains { $0.contains("tool-refused") && $0.hasSuffix("run_terminal_command") } && s.toolLog().contains { $0.contains("tool-blocked") && $0.hasSuffix("run_terminal_command") }, "a. \(tool): the log names the refused tool, then blocked")
            } else {
                // Review fix (Dec 13): the session's zero-tool check alone is not proof; the line says what the helper reported.
                check(sawLine && !s.activities.contains { $0.contains("blocked") }, "a. \(tool): regression: a call the helper fails on its own says it reported failure, never \"blocked\", even in a session Grok reported offers no tool (\(s.activities))")
                check(s.toolLog().contains { $0.contains("tool-failed") && $0.hasSuffix("unrecognized tool") } && !s.toolLog().contains { $0.contains("tool-blocked") } && !s.log().contains { $0.contains("mystery_tool") }, "a. \(tool): logged as failed under \"unrecognized tool\", never as given and never blocked (\(s.toolLog()))")
            }
            #if SILKWIRE_TEST_HARNESS
            let copy = await GrokTurnLog.copyText(for: first)
            check(copy.contains("posted  status=completed"), "a. \(tool): Copy timing for this reply works and shows it completed")
            #endif
            s.store.disconnect()
        }

        // b. The channel is actually gone (the helper exits mid-reply after a refused tool).
        print("\n== b. real disconnect")
        do {
            let s = try await scene("tool-unknown-then-drop")
            s.claude.delay = .milliseconds(1500)
            s.claude.reply = { $0.contains(handed) ? "Noted." : "Over to you, @Grok." }
            let ask = "Please look at the dock spacing (stay-connected drop)."
            s.send(ask, to: "claude,grok")
            let first = s.lastJasonRequest() ?? ""
            var mismatch: [String] = []
            do {
                // Watch every moment the seat says disconnected: the reply and footer must agree.
                let end = Date().addingTimeInterval(25)
                while Date() < end {
                    s.sample()
                    if s.store.seats["grok"]?.state == "disconnected" {
                        let reply = s.grokReply(first)
                        if ["streaming", "sending"].contains(reply?.state ?? "") { mismatch.append("reply still \(reply!.state)") }
                        if s.footer().contains("Grok") { mismatch.append("footer: \(s.footer())") }
                    }
                    if !s.store.busy, s.grokReply(first).map({ !["streaming", "queued", "sending"].contains($0.state) }) == true, s.store.seats["grok"]?.state == "disconnected" { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                try await Task.sleep(for: .milliseconds(1500)); s.sample()
            }
            let reply = s.grokReply(first)
            let state = s.store.columnState(s.room)
            print("   Grok reply [\(reply?.state ?? "none")] detail=\(reply?.detail ?? "")")
            print("   seat states \(s.seatStates); footers \(s.footers); handoff lines \(s.handoffLines())")
            check(s.store.seats["grok"]?.state == "disconnected", "b. the seat is disconnected")
            check(state?.disconnected.contains("grok") == true, "b. Reconnect is offered on Grok's chip")
            check(reply?.state == "unconfirmed" && (reply?.detail ?? "").contains("Reconnect Grok"), "b. the reply says its outcome is unconfirmed and to reconnect (\(reply?.state ?? "none"))")
            check((reply?.detail ?? "").contains("Nothing was resent"), "b. the reply says nothing was resent")
            check(s.handoffLines().contains { $0.contains("Grok (disconnected in this room)") }, "b. the handoff line says Grok is disconnected (\(s.handoffLines()))")
            check(mismatch.isEmpty, "b. whenever the seat said disconnected, the reply and footer agreed (\(mismatch.prefix(3)))")
            check(s.footer() == "(silent)", "b. the footer is silent, nobody is replying (\(s.footer()))")
            check(s.prompts().count == 1 && s.launches == 1, "b. nothing was resent and no helper was restarted on its own (prompts \(s.prompts().count), launches \(s.launches))")
            s.store.disconnect()
        } catch { check(false, "b. \(error.localizedDescription)") }

        // c. A tool Grok starts without asking: stopped; Grok stays connected; the next message works.
        print("\n== c. tool run without asking")
        do {
            let s = try await scene("tool-ran")
            let ask = "Please read the notes (stay-connected tool-ran)."
            s.send(ask, to: "grok")
            let first = s.lastJasonRequest() ?? ""
            try await s.wait("tool-ran: reply settles") { !s.store.busy && s.grokReply(first).map { !["streaming", "queued", "sending"].contains($0.state) } == true }
            let reply = s.grokReply(first)
            print("   Grok reply [\(reply?.state ?? "none")] detail=\(reply?.detail ?? "")")
            check(reply?.state != "completed", "c. the reply is not reported as a normal completion")
            check((reply?.detail ?? "").contains("read a file"), "c. the reply names the tool in plain words (\(reply?.detail ?? ""))")
            // grok-stay-connected-2: only what Silkwire knows: what the helper reported, that
            // Silkwire stopped the reply, and the path that follows (fresh session next time).
            check((reply?.detail ?? "").hasPrefix("Grok tried to read a file, and Grok's helper reported it running without Silkwire's approval, so Silkwire stopped this reply. Silkwire doesn't know what the tool did.")
                  && (reply?.detail ?? "").contains("his next message starts a fresh session") && !(reply?.detail ?? "").contains("didn't run") && !(reply?.detail ?? "").contains("blocked"),
                  "c. the reply says what the helper reported and that Silkwire stopped it, never that the tool didn't run (\(reply?.detail ?? ""))")
            check(!s.seatStates.contains("disconnected") && s.store.seats["grok"]?.state == "connected", "c. the seat stays connected (\(s.seatStates))")
            try s.mode("good")
            s.send("Thanks. Second message (stay-connected tool-ran).", to: "grok")
            let second = s.lastJasonRequest() ?? ""
            try await s.wait("tool-ran: second reply") { !s.store.busy && s.grokReply(second)?.state == "completed" }
            check(s.grokReply(second)?.state == "completed", "c. the next message is answered without pressing Reconnect")
            print("   prompts to Grok: \(s.prompts().count); launches \(s.launches); sessions opened \(s.count("session-opened"))")
            check(s.prompts().count == 2, "c. Grok got exactly two prompts; the stopped one was not resent (\(s.prompts().count))")
            // What the fresh session gets (for the report's context answer).
            let next = s.prompts().last ?? ""
            print("   CONTEXT launches=\(s.launches) sessions opened=\(s.count("session-opened")) prompt sessions=\(s.promptSessions)")
            print("   CONTEXT second prompt contains the stopped message's text: \(next.contains(ask)); contains the stopped reply's partial text: \(next.contains("Let me check that")); bytes \(next.utf8.count) vs first \(s.prompts().first?.utf8.count ?? 0)")
            check(s.launches == 2 && Set(s.promptSessions).count == 2, "c. the next message ran in a new helper and a fresh session (launches \(s.launches), sessions \(Set(s.promptSessions).count))")
            check(next.contains(ask), "c. the fresh session's prompt carries the room's catch-up, including the message whose reply was stopped (as history, not as a new request)")
            check(s.toolLog().contains { $0.contains("tool-ran") && $0.hasSuffix("read_file") }, "c. the log names the tool")
            s.store.disconnect()
        } catch { check(false, "c. \(error.localizedDescription)") }

        // d. Two messages for Grok: the first is running when the second is sent, then the channel
        // drops. The first attempt's ending must be shown on the first message only; the second,
        // never sent, must not inherit it, and the footer must not keep saying Grok is replying.
        print("\n== d. a second message queued when the channel drops")
        do {
            let s = try await scene("tool-unknown-then-drop")
            try Data().write(to: s.peer.appendingPathComponent("hold-tool"))
            s.send("First message (stay-connected queued).", to: "grok")
            let first = s.lastJasonRequest() ?? ""
            try await s.wait("d: Grok is replying to the first") { s.grokReply(first)?.text.contains("Let me check that") == true }
            s.send("Second message while Grok is busy (stay-connected queued).", to: "grok")
            let second = s.lastJasonRequest() ?? ""
            try await Task.sleep(for: .milliseconds(300))
            print("   before the drop: second=\(second != first) Grok second reply [\(s.grokReply(second)?.state ?? "none")] footer=\(s.footer())")
            var mismatch: [String] = []
            try Data().write(to: s.peer.appendingPathComponent("release-tool"))
            let end = Date().addingTimeInterval(20)
            while Date() < end {
                s.sample()
                if s.store.seats["grok"]?.state == "disconnected" {
                    if ["streaming", "sending"].contains(s.grokReply(first)?.state ?? "") { mismatch.append("first reply still \(s.grokReply(first)!.state)") }
                    if s.footer().contains("Grok") { mismatch.append("footer: \(s.footer())") }
                }
                if s.store.seats["grok"]?.state == "disconnected", s.grokReply(first).map({ !["streaming", "queued", "sending"].contains($0.state) }) == true { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            try await Task.sleep(for: .milliseconds(1500)); s.sample()
            let r1 = s.grokReply(first), r2 = s.grokReply(second)
            print("   first [\(r1?.state ?? "none")] \(r1?.detail ?? "")")
            print("   second [\(r2?.state ?? "none")] \(r2?.detail ?? "")")
            print("   seat states \(s.seatStates); footers \(s.footers); handoff lines \(s.handoffLines()); prompts \(s.prompts().count)")
            check(r1?.state == "unconfirmed" && (r1?.detail ?? "").contains("Reconnect Grok"), "d. the first message shows the dropped attempt (\(r1?.state ?? "none"))")
            check(!(r2?.detail ?? "").contains("Partial output received") && r2?.state != "unconfirmed", "d. the second message, never sent, doesn't inherit the first attempt's ending (\(r2?.state ?? "none"): \(r2?.detail ?? ""))")
            check(mismatch.isEmpty, "d. whenever the seat said disconnected, the first reply and footer agreed (\(mismatch.prefix(3)))")
            check(s.prompts().count == 1, "d. only the first message reached Grok; nothing was resent (\(s.prompts().count))")
            check(!s.footer().contains("Grok"), "d. the footer doesn't say Grok is replying (\(s.footer()))")
            s.store.disconnect()
        } catch { check(false, "d. \(error.localizedDescription)") }

        /// Words a status line or reply must never use: claims about the tool Silkwire can't know.
        func overclaims(_ texts: [String]) -> [String] { texts.filter { $0.contains("didn't run") || $0.contains("carries on") || $0.contains("Refused;") } }

        // e. A permission request with no Reject choice: answered Cancelled, which ends his turn.
        print("\n== e. permission request with no Reject choice")
        do {
            let s = try await scene("tool-permission-noreject")
            let ask = "Please check the build (stay-connected no-reject)."
            try s.holdAfterTool()
            s.send(ask, to: "grok")
            let sawLine = await s.seesActivity("Grok tried to run a terminal command. The request offered no Reject choice, so Silkwire is cancelling Grok's turn.")
            let first = s.lastJasonRequest() ?? ""
            try await s.wait("no-reject: reply settles") { !s.store.busy && s.grokReply(first).map { !["streaming", "queued", "sending"].contains($0.state) } == true }
            let reply = s.grokReply(first)
            let answer = s.methods().first { $0["method"] as? String == "permission-answer" }
            print("   Grok reply [\(reply?.state ?? "none")] detail=\(reply?.detail ?? "")")
            print("   activities \(s.activities); tool log \(s.toolLog())")
            check(answer?["outcome"] as? String == "cancelled" && (answer?["option"] == nil || answer?["option"] is NSNull), "e. Silkwire keeps the safe answer, Cancelled, never an Allow option (\(answer?["outcome"] ?? "none"))")
            check(s.count("turn-cancelled-by-answer") == 1, "e. the helper ended the turn on that answer")
            check(sawLine, "e. the status line says Silkwire cancelled Grok's turn (\(s.activities))")
            check(!s.activities.contains { $0.contains("refused") || $0.contains("still going") } && overclaims(s.activities).isEmpty, "e. no status line says he was refused or that his reply goes on")
            check(reply?.state != "completed" && (reply?.detail ?? "").hasPrefix("Grok tried to run a terminal command. It was blocked: the request offered no Reject choice, so Silkwire cancelled Grok's turn.") && (reply?.detail ?? "").contains("Nothing was resent"),
                  "e. the reply ends, names the tool, and says it was blocked because Silkwire cancelled Grok's turn (\(reply?.state ?? "none"): \(reply?.detail ?? ""))")
            check(s.toolLog().contains { $0.contains("tool-cancelled-turn") && $0.hasSuffix("run_terminal_command") } && !s.toolLog().contains { $0.contains("tool-refused") }, "e. the log says cancelled-turn, not refused")
            check(!s.seatStates.contains("disconnected") && s.store.seats["grok"]?.state == "connected", "e. the seat stays connected (\(s.seatStates))")
            try s.mode("good")
            s.send("Second message (stay-connected no-reject).", to: "grok")
            let second = s.lastJasonRequest() ?? ""
            try await s.wait("no-reject: second reply") { !s.store.busy && s.grokReply(second)?.state == "completed" }
            check(s.grokReply(second)?.state == "completed" && s.launches == 1 && Set(s.promptSessions).count == 1, "e. the next message is answered in the same helper and session (launches \(s.launches), sessions \(Set(s.promptSessions).count))")
            check(s.prompts().count == 2, "e. nothing was resent (\(s.prompts().count) prompts)")
            s.store.disconnect()
        } catch { check(false, "e. \(error.localizedDescription)") }

        // f. A client call (terminal/create): an error back to Grok; the reply continues.
        print("\n== f. client call")
        do {
            let s = try await scene("tool-client-call")
            try s.holdAfterTool()
            s.send("Please list the files (stay-connected client call).", to: "grok")
            let sawLine = await s.seesActivity("Grok tried to run a terminal command. It was blocked.")
            let first = s.lastJasonRequest() ?? ""
            try await s.wait("client call: reply settles") { !s.store.busy && s.grokReply(first).map { !["streaming", "queued", "sending"].contains($0.state) } == true }
            let reply = s.grokReply(first)
            let answer = s.methods().first { $0["method"] as? String == "client-call-answer" }
            print("   Grok reply [\(reply?.state ?? "none")]; answer \(answer ?? [:]); activities \(s.activities); tool log \(s.toolLog())")
            check(answer?["code"] as? Int == -32601 && answer?["message"] as? String == "Not available in Silkwire.", "f. the call is answered with an error, never run")
            check(reply?.state == "completed" && reply?.text.contains("Synthetic Grok reply") == true, "f. the reply continues and finishes normally (\(reply?.state ?? "none"))")
            check(sawLine && !s.activities.contains { $0.contains("SECRET-ARGUMENT") }, "f. the status line says it was blocked, and never shows the arguments (\(s.activities))")
            check(s.toolLog().contains { $0.contains("tool-blocked") && $0.hasSuffix("terminal/create") } && !s.log().contains { $0.contains("SECRET-ARGUMENT") }, "f. the log names the method from the fixed list and never its arguments")
            check(!s.seatStates.contains("disconnected") && s.launches == 1, "f. same helper, seat never disconnected")
            s.store.disconnect()
        } catch { check(false, "f. \(error.localizedDescription)") }

        // g. A bare path as the tool's title, started without asking, then reported failed.
        print("\n== g. path as a tool name")
        do {
            let s = try await scene("tool-path-title")
            try s.holdAfterTool()
            s.send("Please read the notes (stay-connected path title).", to: "grok")
            let sawLine = await s.seesActivity("Grok tried to use a built-in tool Silkwire doesn't recognize. Grok's helper reported that it failed. Silkwire didn't approve it and can't tell whether it started.")
            let first = s.lastJasonRequest() ?? ""
            try await s.wait("path title: reply settles") { !s.store.busy && s.grokReply(first).map { !["streaming", "queued", "sending"].contains($0.state) } == true }
            let reply = s.grokReply(first)
            print("   Grok reply [\(reply?.state ?? "none")]; activities \(s.activities); tool log \(s.toolLog())")
            let everything = s.log() + s.activities + s.store.conversation.messages.flatMap { [$0.text, $0.detail ?? ""] }
            check(!everything.contains { $0.contains("SECRET-PATH") || $0.contains("/Users/someone") }, "g. the path appears nowhere: not in the log, a status line or a message")
            check(s.toolLog().contains { $0.contains("tool-announced") && $0.hasSuffix("unrecognized tool") } && s.toolLog().contains { $0.contains("tool-failed") && $0.hasSuffix("unrecognized tool") } && !s.toolLog().contains { $0.contains("tool-blocked") }, "g. it is logged as failed under \"unrecognized tool\", never blocked")
            check(sawLine && overclaims(s.activities).isEmpty && !s.activities.contains { $0.contains("blocked") }, "g. regression: the status line says the helper reported it failed, never blocked, without the path (\(s.activities))")
            check(reply?.state == "completed", "g. the reply continues (\(reply?.state ?? "none"))")
            s.store.disconnect()
        } catch { check(false, "g. \(error.localizedDescription)") }

        // h. Other "went ahead" statuses: completed, and a status Silkwire doesn't know.
        for (mode, expected) in [("tool-ran-completed", "Grok tried to read a file, and Grok's helper reported it completed without Silkwire's approval, so Silkwire stopped this reply."),
                                 ("tool-ran-unknown", "Grok tried to read a file, and Grok's helper reported it with a status Silkwire doesn't recognize without Silkwire's approval, so Silkwire stopped this reply.")] {
            print("\n== h. \(mode)")
            do {
                let s = try await scene(mode)
                s.send("Please read the notes (stay-connected \(mode)).", to: "grok")
                let first = s.lastJasonRequest() ?? ""
                try await s.wait("\(mode): reply settles") { !s.store.busy && s.grokReply(first).map { !["streaming", "queued", "sending"].contains($0.state) } == true }
                let reply = s.grokReply(first)
                print("   Grok reply [\(reply?.state ?? "none")] detail=\(reply?.detail ?? "")")
                check(reply?.state == "failed" && (reply?.detail ?? "").hasPrefix(expected) && (reply?.detail ?? "").contains("his next message starts a fresh session"), "h. \(mode): the reply ends and says what was reported (\(reply?.detail ?? ""))")
                check(!(s.log() + [reply?.detail ?? ""]).contains { $0.contains("weird_new_status") }, "h. \(mode): an unknown status is never echoed")
                check(!(reply?.detail ?? "").contains("blocked"), "h. \(mode): a tool reported going ahead is never called blocked")
                check(!s.seatStates.contains("disconnected"), "h. \(mode): the seat stays connected")
                s.store.disconnect()
            } catch { check(false, "h. \(mode): \(error.localizedDescription)") }
        }

        // i. A tool reported running between turns (no reply is open): the seat disconnects.
        print("\n== i. tool reported running between turns")
        do {
            let s = try await scene("tool-ran-idle")
            s.send("Hello (stay-connected idle tool).", to: "grok")
            let first = s.lastJasonRequest() ?? ""
            try await s.wait("idle: reply completes") { !s.store.busy && s.grokReply(first)?.state == "completed" }
            try await s.wait("idle: the seat reacts to the tool between turns", seconds: 10) { s.store.seats["grok"]?.state == "disconnected" }
            let seat = s.store.seats["grok"]
            print("   Grok reply [\(s.grokReply(first)?.state ?? "none")]; seat \(seat?.state ?? "none"): \(seat?.message ?? ""); tool log \(s.toolLog())")
            check(s.grokReply(first)?.state == "completed", "i. the finished reply stays finished")
            check(seat?.state == "disconnected" && (seat?.message ?? "").contains("Grok tried to run a terminal command between replies, and Grok's helper reported it going ahead without Silkwire's approval, so Silkwire stopped the helper.") && (seat?.message ?? "").contains("Reconnect Grok"),
                  "i. the seat disconnects, names the tool, and says the helper reported it going ahead and Silkwire stopped the helper (\(seat?.message ?? ""))")
            check(!(seat?.message ?? "").contains("reply"), "i. it doesn't talk about stopping a reply that had already finished")
            check(s.toolLog().contains { $0.contains("tool-ran") && $0.hasSuffix("run_terminal_command") }, "i. the log names the tool")
            check(s.prompts().count == 1, "i. nothing was resent")
            s.store.disconnect()
        } catch { check(false, "i. \(error.localizedDescription)") }

        print("\n\(checks - failures.count)/\(checks) stay-connected checks passed")
        if !failures.isEmpty { print("FAILED: " + failures.joined(separator: " | ")); exit(1) }
    }
}

/// Grok's helper always runs under sandbox-exec; a nested sandbox is refused (exit 77, like the other Grok room suites).
@MainActor func GrokLiveSessionTests_preflight(_ folder: URL) async {
    guard NativeSandboxState.isSandboxed else { return }
    let probe = try? await NativeProcess.run(executable: "/usr/bin/sandbox-exec", arguments: ["-p", "(version 1)(allow default)(deny network*)", "/usr/bin/true"], directory: folder, environment: ["PATH": "/usr/bin:/bin"], timeoutSeconds: 5, outputLimit: 4096, boundedIO: true)
    guard probe?.exitCode != 0 else { return }
    print("SKIP GrokStayConnectedTests: nested sandbox refused (sandbox-exec exit \(probe?.exitCode ?? -1)).")
    exit(77)
}
