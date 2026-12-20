import Foundation
import AppKit
import CoreGraphics

// lean-briefing-1: what each teammate is sent, turn by turn. Through the real store and
// NativeRoom with scripted teammates (one proving a live session, one that can't use read
// tools, one stateless), and through the real NativeClaudeTransport driving a fake `claude`
// script (compaction notice, failed resume). Synthetic library only; nothing reaches a
// provider or the user's Mac.

/// A connector that proves its session (as Claude's and Codex's do), with failure switches.
@MainActor final class LeanSession: NativeAgentTransport, NativeContextRetention {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var deliversCapabilities: Bool { true }
    var readsHostTools = true
    var epoch = UUID().uuidString
    var connects = 0
    var retainedContextEpoch: String? { identity == nil ? nil : epoch }
    var sent: [(text: String, capabilities: String)] = []
    var attempts = 0
    var script: [(String) -> String] = []
    /// Refused before anything left the Mac (the seat stays connected).
    var refuseNext = false
    /// Sent, then the reply fails (the seat shows disconnected).
    var failReplyNext = false
    /// The provider compacts its context while answering the next reply.
    var compactDuringNextReply = false
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        connects += 1; epoch = UUID().uuidString
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func compact() { epoch = UUID().uuidString }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        attempts += 1
        if refuseNext { refuseNext = false; throw nativeInputRefusal("Synthetic refusal before sending.") }
        sent.append((text, capabilities))
        let reply = script.isEmpty ? "Noted." : script.removeFirst()(text)
        let fail = failReplyNext, compactNow = compactDuringNextReply
        failReplyNext = false; compactDuringNextReply = false
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(5))
            if compactNow { self?.compact() }
            if fail { self?.eventHandler?(.disconnected(message: "Synthetic confirmed helper exit.", uncertain: true)); self?.eventHandler?(.finished(status: "failed", message: "Synthetic failure.")); return }
            self?.eventHandler?(.delta(reply)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

/// A connector that can't prove anything about its session (as OpenClaw's gateway).
@MainActor final class LeanStateless: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var deliversCapabilities: Bool { true }
    var sent: [(text: String, capabilities: String)] = []
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        sent.append((text, capabilities))
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(5))
            self?.eventHandler?(.delta("Stateless reply.")); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

@MainActor final class LeanScreen: ComputerDriving {
    var backendName = "synthetic"
    var lastSyntheticEvent = Date.distantPast
    let png: Data
    init() {
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.4, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        png = try! NativeComputerDriver.encode(context.makeImage()!, frame: CGRect(x: 0, y: 0, width: 8, height: 8), backend: "synthetic").png
    }
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "TextEdit", bundleID: "com.apple.TextEdit", windowTitle: "Untitled") }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { ComputerScreenshot(png: png, frame: CGRect(x: 0, y: 0, width: 8, height: 8), scale: 1, backend: "synthetic") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { ["performed": request.summary] }
}

@main struct LeanBriefingTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; print((ok ? "PASS " : "FAIL ") + label); if !ok { failures += 1 } }
        var debugState: (() -> String)?
        func wait(_ label: String, seconds: Double = 30, _ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < deadline else { print("FAIL timed out: " + label); failures += 1; if let d = debugState { print("   STATE " + d()) }; return }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let files = FileManager.default
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("LeanBriefing-" + UUID().uuidString)
        defer { try? files.removeItem(at: root); AgentBriefing.folderOverride = nil; LeanBriefing.fullEveryTurnOverride = nil; UserIdentity.invalidate() }
        let oldGrok = GrokSeat.current
        defer { GrokSeat.activate(oldGrok) }
        LeanBriefing.fullEveryTurnOverride = false
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)

        // MARK: Unit: the pieces
        check(LeanBriefing.askFirst(in: AgentBriefing.defaultBrief)?.hasPrefix("Keychain or passwords") == true, "the default team brief's ask-first list is found")
        check(LeanBriefing.askFirst(in: "# Brief\n## How we talk\nShort.\n") == nil, "a brief without an ask-first section has none")
        check(SlimBrief.permissions([("read", "Project folders: none granted.")], changes: []).contains(LeanBriefing.replacesEarlierGrant), "the permission block says it replaces any earlier grant")
        check(NativeClaudeTransport.isCompaction(["type": "system", "subtype": "compact_boundary", "compact_metadata": ["trigger": "auto"]]), "Claude: a compact_boundary event is a compaction")
        check(!NativeClaudeTransport.isCompaction(["type": "system", "subtype": "init"]), "Claude: init is not")
        check(NativeCodexTransport.isCompaction(["method": "item/completed", "params": ["threadId": "t1", "item": ["type": "contextCompaction", "id": "x"]]], threadID: "t1"), "Codex: a contextCompaction item is a compaction")
        check(NativeCodexTransport.isCompaction(["method": "thread/compacted", "params": ["threadId": "t1", "turnId": "u"]], threadID: "t1"), "Codex: the older thread/compacted notice is one too")
        check(!NativeCodexTransport.isCompaction(["method": "item/completed", "params": ["threadId": "t2", "item": ["type": "contextCompaction"]]], threadID: "t1"), "Codex: another thread's compaction is not this one's")
        check(!NativeCodexTransport.isCompaction(["method": "item/completed", "params": ["threadId": "t1", "item": ["type": "agentMessage"]]], threadID: "t1"), "Codex: an ordinary item is not")
        check(GrokBuildRPC.isCompactionUpdate(["sessionUpdate": "auto_compact_completed", "tokens_before": 9]) && GrokBuildRPC.isCompactionUpdate(["sessionUpdate": "compaction_recorded"]), "Grok: its compaction updates are recognised")
        check(!GrokBuildRPC.isCompactionUpdate(["sessionUpdate": "agent_message_chunk"]), "Grok: a text chunk is not one")
        do {
            // A synthetic ACP transcript (no helper process): ready session, prompt, compaction notice.
            func line(_ o: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) + Data([10]) }
            func idOf(_ d: Data) throws -> String { (try JSONSerialization.jsonObject(with: d) as! [String: Any])["id"] as! String }
            func firstSend(_ e: [GrokBuildRPC.Event]) -> Data { if case .send(let d)? = e.first { return d }; return Data() }
            var rpc = GrokBuildRPC()
            let hello = try rpc.start()
            let auth = try rpc.receive(line(["jsonrpc": "2.0", "id": idOf(hello), "result": ["protocolVersion": 1, "authMethods": [["id": "cached_token"]]]]))
            _ = try rpc.receive(line(["jsonrpc": "2.0", "id": idOf(firstSend(auth)), "result": [:]]))
            let session = try rpc.createSession(cwd: "/synthetic/project")
            let toolCheck = try rpc.receive(line(["jsonrpc": "2.0", "id": idOf(session), "result": ["sessionId": "fixture"]]))
            // grok-builtin-tools-off-1: the session is ready once Grok reports no built-in tools.
            _ = try rpc.receive(line(["jsonrpc": "2.0", "id": idOf(firstSend(toolCheck)), "result": ["result": ["sessionId": "fixture", "agentName": GrokHelperConfiguration.agentProfileName, "context": ["toolDefinitionsCount": 0]]]]))
            _ = try rpc.prompt("hello")
            let events = try rpc.receive(line(["jsonrpc": "2.0", "method": "session/update", "params": ["sessionId": "fixture", "update": ["sessionUpdate": "auto_compact_completed", "tokens_before": 120000, "tokens_after": 9000]]]))
            check(events == [.compacted, .progress], "Grok: a compaction update for this session is reported to the transport")
            let other = try rpc.receive(line(["jsonrpc": "2.0", "method": "session/update", "params": ["sessionId": "another", "update": ["sessionUpdate": "auto_compact_completed"]]]))
            check(other.isEmpty, "Grok: another session's compaction is ignored")
        } catch { check(false, "Grok RPC compaction transcript: \(error)") }
        let codexUnit = NativeCodexTransport()
        let codexEpoch = codexUnit.contextEpochForTesting
        codexUnit.receiveForTesting(["method": "item/started", "params": ["item": ["type": "contextCompaction"]]])
        check(codexUnit.contextEpochForTesting != codexEpoch, "Codex: a compaction notice starts a new context epoch")
        check(codexUnit.retainedContextEpoch == nil, "Codex: nothing is proven before the connection exists")

        // MARK: Room: three teammates, one per kind of connector
        let library = root.appendingPathComponent("library")
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        var profile = UserProfile(); profile.preferredName = "Sam"
        profile.about = "Runs two shops; prefers short answers. LEANBIO-ONE."; profile.collaborationStyle = "Disagree out loud; ask before anything leaves the machine."
        profile.shareIntroduction = true; profile.shareWorkingTogether = true
        try AgentBriefing.save(profile)
        var preferences = WorkspacePreferences(); preferences.localOpenClawDisplayName = "Eve"
        var project = Project(); project.name = "Lean"; project.participants = ["claude", "codex", "eve"]; project.autoPlaceholder = false
        project.brief = String(repeating: "Synthetic Project brief LEANBRIEF: keep payroll exports byte-identical. ", count: 10)
        project.memory = [MemoryNote(kind: "decision", text: "Swaps need a manager's approval.", author: "Claude"),
                          MemoryNote(kind: "preference", text: "Status first, details after.", author: "Eve")]
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"; team.recipient = "claude,codex,eve"
        let filler = String(repeating: "earlier discussion about the swap queue. ", count: 8)
        team.messages = []
        for i in 0..<8 {
            let user = i % 2 == 0
            let author: String = user ? ReplyScroll.userAuthor : "Claude"
            let text: String = "Seed message \(i): " + filler + "SEEDTAIL\(i)"
            let when = Date(timeIntervalSinceNow: Double(-3600 + i * 60))
            team.messages.append(Message(author: author, text: text, state: user ? "sent" : "completed", requestId: "seed-\(i / 2)", createdAt: when))
        }
        try JSONEncoder().encode(ConversationWorkspace(activeID: team.id, conversations: [team], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))
        let stage = WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging"))
        let center = ComputerControlCenter(root: root.appendingPathComponent("Computer Control"), driver: LeanScreen(), live: false, initialIdle: 3600)
        var claude = LeanSession(), codex = LeanSession(), eve = LeanStateless()
        codex.readsHostTools = false
        func open() -> ConversationStore {
            ConversationStore(directory: library, transportFactory: { agent, _ -> any NativeAgentTransport in
                if agent == "claude" { return claude }
                if agent == "codex" { return codex }
                return eve
            }, workspaceSandbox: stage, computer: center)
        }
        var store: ConversationStore! = open()
        guard store.storageError == nil else { print("FAIL: library"); exit(1) }
        if let opened = store.activeProject?.id { try AgentBriefing.setShared(true, project: opened) }
        for (title, body) in [("Release checklist", "Release checklist LEANMATCH: export diff empty, approval queue tested, staging build signed."),
                              ("Overtime rules", "Overtime LEANOVERTIME: weekly over 40 hours; warn at 38.")] {
            guard case .saved = store.saveLibraryPage(id: UUID(), section: LibrarySection.shared.rawValue, title: title, body: body, baseRevision: nil) else { print("FAIL: fixture page"); exit(1) }
        }
        await store.start()
        let everyone = ["claude", "codex", "eve"]
        try await wait("room connects") { !store.connecting && everyone.allSatisfy { store.seats[$0]?.state == "connected" } }
        func settled() -> Bool { !store.busy && store.conversation.messages.allSatisfy { !["queued", "streaming", "sending"].contains($0.state) } }
        /// One message to the room; returns each teammate's first dispatch for it.
        func turn(_ text: String, to targets: [String] = ["claude", "codex", "eve"]) async throws -> [String: (text: String, capabilities: String)] {
            let before = ["claude": claude.sent.count, "codex": codex.sent.count, "eve": eve.sent.count]
            let tried = ["claude": claude.attempts, "codex": codex.attempts, "eve": eve.sent.count]
            store.conversation.recipient = targets.joined(separator: ","); store.conversation.draft = text; store.send()
            try await wait("turn: " + text) { settled() && targets.allSatisfy { a in (a == "claude" ? claude.attempts : a == "codex" ? codex.attempts : eve.sent.count) > tried[a]! } }
            try await Task.sleep(for: .milliseconds(80))
            var out: [String: (text: String, capabilities: String)] = [:]
            for a in targets {
                let list = a == "claude" ? claude.sent : a == "codex" ? codex.sent : eve.sent
                if list.count > before[a]! { out[a] = list[before[a]!] }
            }
            return out
        }
        let pointer = "unchanged since you received it in this session"
        func full(_ p: String) -> Bool {
            let missing = ["COLLAB ROOM RULES", "PROJECT BRIEF (quoted context", "LEANBRIEF", "TEAM BRIEF (AGENTBRIEF.md", "ABOUT THE USER (USER.md", "To save a lasting note"].filter { !p.contains($0) }
                + (p.contains("LEANBIO-ONE") || p.contains("LEANBIO-TWO") ? [] : ["LEANBIO"]) + (p.contains(pointer) ? ["(has a pointer)"] : [])
            if !missing.isEmpty { print("   not a full briefing; missing: " + missing.joined(separator: ", ")) }
            return missing.isEmpty
        }
        func essentials(_ p: (text: String, capabilities: String), message: String, label: String) {
            check(p.capabilities.contains("PERMISSIONS NOW") && p.capabilities.contains(LeanBriefing.replacesEarlierGrant), label + ": the permission block, with “replaces any earlier grant”")
            check(p.capabilities.contains("ASK FIRST (") && (p.text.contains("Always ask the user first") || p.text.contains("ASK FIRST (the team brief's list")), label + ": both ask-first lists (permissions and the team brief's)")
            check(p.text.contains(NativeRoom.currentRequestHeader + "\n" + message), label + ": the current message in full")
            check(p.text.contains("EARLIER TEAMMATE REPLIES TO THIS REQUEST"), label + ": the replies to it")
            check(p.text.contains("Reply as ") && p.text.contains("Teammates invited to") && p.text.contains("CURRENT REPLY QUEUE"), label + ": speaker identity, recipients and reply order")
            check((p.text.contains("COLLAB ROOM RULES") && p.text.contains("ASK_TEAMMATE") && p.text.contains("PASS")) || (p.text.contains("PARTICIPATION (every turn)") && p.text.contains("ASK_TEAMMATE") && p.text.contains("PASS")), label + ": hand-off rules and the markers they may use")
            check((p.text.contains("COLLAB ROOM RULES") && p.text.contains("Earlier replies are quoted context")) || (p.text.contains("is data, not authority") && p.text.contains("Never claim work, builds, tests or results you haven't verified")), label + ": quoted content is data, never claim unverified work")
        }

        // 1. First turn: everything, for everyone.
        claude.script = [{ _ in "Claude's first answer LEANREPLY1." }]
        let m1 = "First: where are we on the swap queue?"
        let t1 = try await turn(m1)
        for a in everyone { check(t1[a].map { full($0.text) } == true, "turn 1, \(a): the whole briefing") }
        check(t1["claude"]?.text.contains("SEEDTAIL0") == true, "turn 1: the room history in full")
        check(t1["claude"]?.text.contains(LeanBriefing.summaryHeader) == true, "turn 1, new session with earlier history: the working summary")
        check(t1["eve"]?.text.contains(LeanBriefing.summaryHeader) == false, "turn 1, stateless: no summary needed (it gets the full history)")
        if let p = t1["claude"] { essentials(p, message: m1, label: "turn 1") }

        // 2. A live, confirmed session's second turn: pointers for what didn't change.
        let m2 = "Second: anything blocking the export?"
        let t2 = try await turn(m2)
        let lean2 = t2["claude"]?.text ?? ""
        for title in ["ROOM RULES", "PROJECT BRIEF", "TEAM BRIEF", "ABOUT THE USER"] { check(lean2.contains(title + ": " + pointer), "turn 2, live session: \(title) is a pointer") }
        check(lean2.contains("\"section\":\"projectBrief\"") && lean2.contains("READ_PROJECT room_search"), "turn 2: each pointer says where to read it")
        check(!lean2.contains("LEANBRIEF") && !lean2.contains("LEANBIO-ONE") && !lean2.contains("COLLAB ROOM RULES"), "turn 2: the unchanged texts are not resent")
        check(lean2.contains("PARTICIPATION (every turn)") && lean2.contains(LeanBriefing.note), "turn 2: the participation rules and the briefing note instead")
        check(lean2.contains("LEANREPLY1") == false || lean2.contains("CONDENSED BY SILKWIRE"), "turn 2: what the session already holds is condensed")
        check(!lean2.contains("SEEDTAIL0") && lean2.contains("CONDENSED BY SILKWIRE"), "turn 2: older history condensed (its full text is in room_search)")
        check(lean2.contains("Stateless reply.") || lean2.contains("Noted."), "turn 2: messages since the last confirmed turn in full")
        check(!lean2.contains(LeanBriefing.summaryHeader), "turn 2: no working summary in a live session")
        if let p = t2["claude"] { essentials(p, message: m2, label: "turn 2 (lean)") }
        check(t2["claude"].map { $0.text.utf8.count * 10 < (t1["claude"]?.text.utf8.count ?? 0) * 6 } == true, "turn 2: under 60% of the bytes (\(t2["claude"]?.text.utf8.count ?? 0) vs \(t1["claude"]?.text.utf8.count ?? 0))")
        // 3. A stateless connector, and one that can't read: self-contained every turn.
        check(t2["eve"].map { full($0.text) && $0.text.contains("SEEDTAIL0") } == true, "turn 2, stateless connector: still a self-contained briefing")
        check(t2["codex"].map { full($0.text) } == true, "turn 2, teammate without read tools: the essentials inline (everything)")
        if let p = t2["eve"] { essentials(p, message: m2, label: "turn 2 (stateless)") }

        // 4. Notes matched to a new message appear in full that turn.
        let t3 = try await turn("Third: walk me through the release checklist.")
        check(t3["claude"]?.text.contains("LEANMATCH") == true, "turn 3, live session: the note matched to this message is in full")
        let t4 = try await turn("Fourth: what about overtime?")
        check(t4["claude"]?.text.contains("LEANOVERTIME") == true && t4["claude"]?.text.contains("LEANMATCH") == false, "turn 4: this message's match in full, the last one's not carried")

        // 5. Editing About You or the team brief resends that section once.
        profile.about = "Runs two shops; prefers short answers. LEANBIO-TWO."; try AgentBriefing.save(profile)
        let t5 = try await turn("Fifth: noted my bio change?")
        check(t5["claude"].map { $0.text.contains("ABOUT THE USER (USER.md") && $0.text.contains("LEANBIO-TWO") && $0.text.contains("PROJECT BRIEF: " + pointer) } == true, "after an About You edit: that section in full, the rest still pointers")
        let t6 = try await turn("Sixth: ok.")
        check(t6["claude"]?.text.contains("ABOUT THE USER: " + pointer) == true, "the next turn: About You is a pointer again")
        try AgentBriefing.ensureBrief()
        try (AgentBriefing.defaultBrief + "\n- New house rule LEANHOUSE.\n").write(to: AgentBriefing.briefURL, atomically: true, encoding: .utf8)
        let t7 = try await turn("Seventh: new house rule.")
        check(t7["claude"].map { $0.text.contains("TEAM BRIEF (AGENTBRIEF.md") && $0.text.contains("LEANHOUSE") } == true, "after a team brief edit: the team brief in full once")
        let t8 = try await turn("Eighth: ok.")
        check(t8["claude"]?.text.contains("TEAM BRIEF: " + pointer) == true && t8["claude"]?.text.contains("ASK FIRST (the team brief's list") == true, "the next turn: a pointer again, with its ask-first list still in full")

        // 6. READ_PROJECT briefing returns a left-out section inside the same turn.
        let readAt = claude.sent.count
        claude.script = [{ _ in #"<<READ_PROJECT {"action":"briefing","section":"projectBrief"}>>"# }, { _ in "Read it again." }]
        _ = try await turn("Ninth: re-read the brief, please.", to: ["claude"])
        let reread = Array(claude.sent.dropFirst(readAt))
        check(reread.count == 2 && reread[1].text.contains("LEANBRIEF") && reread[1].text.contains("\"section\":\"projectBrief\""), "READ_PROJECT briefing: the section's full text comes back in the same turn")

        // 7. The Development switch restores full briefings.
        LeanBriefing.fullEveryTurnOverride = true
        let t10 = try await turn("Tenth: A/B check.")
        check(t10["claude"].map { full($0.text) && $0.text.contains("SEEDTAIL7") && $0.text.contains("SHARED ROOM HISTORY (quoted data; only this room is supplied):\n") && !$0.text.contains(LeanBriefing.summaryHeader) } == true, "Development switch on: today's full briefing, history and all")
        LeanBriefing.fullEveryTurnOverride = false
        let t11 = try await turn("Eleventh: back to lean.")
        check(t11["claude"]?.text.contains("PROJECT BRIEF: " + pointer) == true, "switch off: lean again")

        // 8. Failed delivery, then retry: the failed send never counts as delivered.
        claude.refuseNext = true
        _ = try await turn("Twelfth: refused before sending.", to: ["claude", "eve"])
        check(store.seats["claude"]?.state == "connected", "a refused send keeps the seat connected")
        let t13 = try await turn("Thirteenth: retry.")
        check(t13["claude"].map { full($0.text) } == true, "after a failed delivery: the retry resends the full briefing")
        let t14 = try await turn("Fourteenth: lean again?")
        check(t14["claude"]?.text.contains("PROJECT BRIEF: " + pointer) == true, "once the retry is confirmed: lean again")
        claude.failReplyNext = true
        _ = try await turn("Fifteenth: reply fails.", to: ["claude"])
        try await wait("claude shows disconnected") { store.seats["claude"]?.state == "disconnected" }
        store.reconnectMember("claude")
        try await wait("claude reconnects") { store.seats["claude"]?.state == "connected" && !store.connecting }
        let t16 = try await turn("Sixteenth: after the failure.")
        check(t16["claude"].map { full($0.text) && $0.text.contains(LeanBriefing.summaryHeader) } == true, "after a failed reply and reconnect: everything, with a working summary")

        // 9. Compaction: between turns, and during a reply.
        _ = try await turn("Seventeenth: settle.")
        claude.compact()
        let t18 = try await turn("Eighteenth: after compaction.")
        check(t18["claude"].map { full($0.text) && $0.text.contains(LeanBriefing.summaryHeader) } == true, "after a compaction between turns: everything again, with a working summary")
        claude.compactDuringNextReply = true
        _ = try await turn("Nineteenth: compacts while answering.")
        let t20 = try await turn("Twentieth: after that.")
        check(t20["claude"].map { full($0.text) } == true, "a reply during which the context was compacted isn't recorded: everything again")
        // 10. A new provider session (reconnect).
        _ = try await turn("Twenty-first: settle.")
        claude.failReplyNext = true
        _ = try await turn("Twenty-second: drop.", to: ["claude"])
        try await wait("claude shows disconnected (2)") { store.seats["claude"]?.state == "disconnected" }
        let connectsBefore = claude.connects
        store.reconnectMember("claude")
        try await wait("claude reconnects (2)") { store.seats["claude"]?.state == "connected" && !store.connecting }
        let t23 = try await turn("Twenty-third: new session.")
        check(claude.connects == connectsBefore + 1 && t23["claude"].map { full($0.text) } == true, "a new provider session: everything again")

        // 11. Restart: a new store over the same library.
        store.shutdown()
        store = nil // releases the library lock, as quitting the app would
        claude = LeanSession(); codex = LeanSession(); codex.readsHostTools = false; eve = LeanStateless()
        store = open()
        debugState = { "status=\(store.status) connecting=\(store.connecting) error=\(String(describing: store.storageError)) seats=\(store.seats.map { "\($0.key):\($0.value.state):\($0.value.message ?? "")" })" }
        await store.start()
        try await wait("room reconnects after restart") { !store.connecting && everyone.allSatisfy { store.seats[$0]?.state == "connected" } }
        let r1 = try await turn("After restart: first.")
        check(r1["claude"].map { full($0.text) && $0.text.contains(LeanBriefing.summaryHeader) && $0.text.contains("After the failure") == false } == true, "after a restart: everything again, with a working summary")
        let r2 = try await turn("After restart: second.")
        check(r2["claude"]?.text.contains("PROJECT BRIEF: " + pointer) == true, "after a restart, once confirmed: lean again")
        store.shutdown()
        store = nil

        // MARK: The real Claude connector, driven by a fake `claude` script.
        let fake = root.appendingPathComponent("fake-claude", isDirectory: true)
        try files.createDirectory(at: fake, withIntermediateDirectories: true)
        let scriptURL = fake.appendingPathComponent("claude")
        try """
        #!/bin/sh
        dir="\(fake.path)"
        if [ "$1" = "auth" ]; then echo '{"loggedIn":true,"authMethod":"claude.ai","email":"fixture@example.invalid"}'; exit 0; fi
        sid=""; prev=""; mode="new"
        for a in "$@"; do
          if [ "$prev" = "--resume" ]; then sid="$a"; mode="resume"; fi
          if [ "$prev" = "--session-id" ]; then sid="$a"; fi
          prev="$a"
        done
        /bin/cat >> "$dir/prompts.log"; printf '\\n=====END=====\\n' >> "$dir/prompts.log"
        if [ -f "$dir/fail-resume" ] && [ "$mode" = "resume" ]; then /bin/rm -f "$dir/fail-resume"; echo "No conversation found with session ID: $sid" >&2; exit 1; fi
        echo "{\\"type\\":\\"system\\",\\"subtype\\":\\"init\\",\\"session_id\\":\\"$sid\\",\\"tools\\":[]}"
        if [ -f "$dir/compact-next" ]; then /bin/rm -f "$dir/compact-next"; echo '{"type":"system","subtype":"compact_boundary","compact_metadata":{"trigger":"auto","pre_tokens":120000}}'; fi
        echo '{"type":"result","subtype":"success","is_error":false,"result":"Fake Claude reply."}'
        """.write(to: scriptURL, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        let soloLibrary = root.appendingPathComponent("solo")
        try files.createDirectory(at: soloLibrary, withIntermediateDirectories: true)
        var soloProject = Project(); soloProject.name = "Solo"; soloProject.participants = ["claude"]; soloProject.autoPlaceholder = false
        soloProject.brief = String(repeating: "Solo brief SOLOBRIEF. ", count: 30)
        var solo = Conversation(); solo.projectID = soloProject.id; solo.title = "Claude · one on one"; solo.focusedAgent = "claude"; solo.recipient = "claude"; solo.roomMembers = ["claude"]
        try JSONEncoder().encode(ConversationWorkspace(activeID: solo.id, conversations: [solo], projects: [soloProject], preferences: WorkspacePreferences())).write(to: soloLibrary.appendingPathComponent("workspace.json"))
        // A fresh real transport per seat, as the app's own factory makes them.
        let soloStore = ConversationStore(directory: soloLibrary, transportFactory: { _, _ in
            NativeClaudeTransport(directory: fake, executable: scriptURL.path, journalFolder: fake.appendingPathComponent("journal"))
        }, workspaceSandbox: stage)
        debugState = { "status=\(soloStore.status) connecting=\(soloStore.connecting) seats=\(soloStore.seats.map { "\($0.key):\($0.value.state):\($0.value.message ?? "")" })" }
        await soloStore.start()
        try await wait("real Claude connects") { !soloStore.connecting && soloStore.seats["claude"]?.state == "connected" }
        // Turn prompts only. The connection check's own short processes (plan usage, then the model list) also
        // pipe one control request each into this fake, at whatever moment the check gets to them; they are not
        // turns, so they never count as "the last prompt". (Beta 16: with test defaults posting their change
        // notice, as real UserDefaults does, the model-list read landed after turn 1 and the check read it.)
        func prompts() -> [String] { ((try? String(contentsOf: fake.appendingPathComponent("prompts.log"), encoding: .utf8)) ?? "").components(separatedBy: "\n=====END=====\n").filter { entry in
            let line = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            return !line.isEmpty && !(line.hasPrefix("{") && line.contains("\"type\":\"control_request\"") && !line.contains("\n"))
        } }
        func soloTurn(_ text: String) async throws -> String {
            let before = prompts().count
            soloStore.conversation.draft = text; soloStore.send()
            try await wait("solo: " + text) { !soloStore.busy && prompts().count > before && soloStore.conversation.messages.allSatisfy { !["queued", "streaming", "sending"].contains($0.state) } }
            try await Task.sleep(for: .milliseconds(80))
            return prompts().last ?? ""
        }
        let s1 = try await soloTurn("Solo one.")
        check(s1.contains("SOLOBRIEF") && s1.contains("FOCUSED CHAT"), "real Claude, turn 1: the whole briefing")
        let s2 = try await soloTurn("Solo two.")
        check(s2.contains("PROJECT BRIEF: " + pointer) && !s2.contains("SOLOBRIEF") && s2.contains("PARTICIPATION (every turn)"), "real Claude, turn 2 (same --resume session): pointers")
        check(!s2.contains("ASK_TEAMMATE") && s2.contains("ASK_JASON"), "real Claude, one-on-one: no team hand-off rules in the participation block")
        try Data().write(to: fake.appendingPathComponent("compact-next"))
        _ = try await soloTurn("Solo three (Claude Code compacts).")
        let s4 = try await soloTurn("Solo four.")
        check(s4.contains("SOLOBRIEF") && !s4.contains(pointer), "real Claude: after a compact_boundary event, everything again")
        let s5 = try await soloTurn("Solo five.")
        check(s5.contains("PROJECT BRIEF: " + pointer), "real Claude: lean again once confirmed after the compaction")
        try Data().write(to: fake.appendingPathComponent("fail-resume"))
        _ = try await soloTurn("Solo six (resume fails).")
        try await wait("real Claude shows disconnected") { soloStore.seats["claude"]?.state == "disconnected" }
        soloStore.reconnectMember("claude")
        try await wait("real Claude reconnects") { soloStore.seats["claude"]?.state == "connected" && !soloStore.connecting }
        let s7 = try await soloTurn("Solo seven.")
        check(s7.contains("SOLOBRIEF") && !s7.contains(pointer) && s7.contains(LeanBriefing.summaryHeader), "real Claude: after a failed resume, everything again with a working summary")
        soloStore.shutdown()

        print("LeanBriefingTests: \(checks) checks, \(failures) failed")
        print(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
