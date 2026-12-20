import Foundation
import AppKit

// lean-briefing-1, step 1: MEASURE FIRST. One synthetic team room with four teammates, one per
// connector type (Claude's resumable CLI session, Codex's app-server thread, the local OpenClaw
// gateway, Grok's live helper session), five turns. Records what each teammate receives per
// dispatch: total bytes and bytes per section. Nothing reaches a provider; the library is a
// temporary folder. The scenario part of this file is written against APIs the start revision
// (75ee576) already has, so the same scenario measures before and after. Only the block
// between the two AFTER-ONLY marker lines below (the fakes declaring what their real connector can
// prove about its session) is absent from the copy that measured the start revision.
//
// Output: LEAN_MEASURE_OUT=/path/file.json (default: a temporary file, printed).
// LEAN_MEASURE_FULL=1 turns on the Development switch "Full briefing every turn" (A/B check).

/// Claude-like and Codex-like: a provider session that keeps this room's earlier turns.
@MainActor final class MeasureSessionTeammate: NativeAgentTransport {
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var deliversCapabilities: Bool { true }
    var sent: [(text: String, capabilities: String)] = []
    var reply: (Int) -> String
    var epoch = UUID().uuidString
    init(_ agent: String, reply: @escaping (Int) -> String) { self.agent = agent; self.reply = reply }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        epoch = UUID().uuidString
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        sent.append((text, capabilities))
        let answer = reply(sent.count)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(3))
            self?.eventHandler?(.delta(answer)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

/// OpenClaw-like: its gateway session may be compacted without any notice to Silkwire.
@MainActor final class MeasureGatewayTeammate: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var deliversCapabilities: Bool { true }
    var sent: [(text: String, capabilities: String)] = []
    var reply: (Int) -> String
    init(reply: @escaping (Int) -> String) { self.reply = reply }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        sent.append((text, capabilities))
        let answer = reply(sent.count)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(3))
            self?.eventHandler?(.delta(answer)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

/// Grok-like: a live helper session (GrokLiveSession), measured as the packet Grok's
/// transport would build (GrokWelcomeWagon), exactly as NativeGrokTransport does.
@MainActor final class MeasureGrokTeammate: NativeAgentTransport, GrokLiveSession {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var deliversCapabilities: Bool { true }
    var sent: [(text: String, capabilities: String, packet: Int, continuing: Bool)] = []
    var reply: (Int) -> String
    private(set) var liveSessionEpoch: String?
    init(reply: @escaping (Int) -> String) { self.reply = reply }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func prepareLiveSession() async throws { if liveSessionEpoch == nil { liveSessionEpoch = UUID().uuidString } }
    func sendLive(continuing: GrokTurnText?, epoch: String?, full: GrokTurnText, requestID: String, capabilities: String) async throws -> GrokSentTurn {
        let live = liveSessionEpoch ?? UUID().uuidString
        let remembers = continuing != nil && epoch == live
        let text = remembers ? continuing!.text : full.text
        let packet = GrokWelcomeWagon.packet(name: names["grok"] ?? "Grok", context: text, capabilities: capabilities, continuing: remembers)
        sent.append((text, capabilities, packet.utf8.count, remembers))
        let answer = reply(sent.count)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(3))
            self?.eventHandler?(.replace(answer)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
        return GrokSentTurn(epoch: live, continuing: remembers, bytes: packet.utf8.count)
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        try await prepareLiveSession()
        _ = try await sendLive(continuing: nil, epoch: nil, full: GrokTurnText(text: text, attachments: []), requestID: requestID, capabilities: capabilities)
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

// AFTER-ONLY BEGIN
// What each real connector can prove (see NativeClaudeTransport / NativeCodexTransport
// retainedContextEpoch): Claude and Codex report a confirmed, uncompacted session; OpenClaw
// and Grok declare nothing (stateless for briefing purposes).
extension MeasureSessionTeammate: NativeContextRetention {
    var retainedContextEpoch: String? { identity == nil ? nil : epoch }
}
// AFTER-ONLY END

/// Splits a prompt into sections by the headers Silkwire puts at the start of a line.
/// Pointer lines start with their section's own title, so they count toward that section.
enum MeasureSections {
    static let starts: [(String, String)] = [
        ("CURRENT CAPABILITIES:", "capabilitiesLine"),
        ("PERMISSIONS NOW", "capabilitiesLine"),
        ("CURRENT REPLY QUEUE", "participation"), ("CURRENT REPLY MODE", "participation"),
        ("PARTICIPATION", "participation"), ("Teammates invited to", "participation"), ("Reply as ", "participation"),
        ("COLLAB ROOM RULES", "roomRules"), ("FOCUSED CHAT", "roomRules"), ("OPEN FLOOR", "roomRules"), ("READ FIRST", "roomRules"),
        ("ROOM RULES", "roomRules"),
        ("When you need the user's decision", "roomRules"), ("After the first round", "roomRules"),
        ("BRIEFING NOTE", "briefingNote"),
        ("PROJECT BRIEF", "projectBrief"),
        ("TEAM BRIEF", "teamBrief"), ("ASK FIRST", "askFirst"),
        ("ABOUT THE USER", "aboutYou"),
        ("Forge queue", "currentWork"), ("Forge unavailable", "currentWork"),
        ("PROJECT MEMORY", "savedNotes"), ("SAVED NOTES", "savedNotes"),
        ("SHARED BUILD ARTIFACTS", "artifacts"), ("TASK BOARDS", "artifacts"),
        ("WORKING SUMMARY", "workingSummary"),
        ("SHARED ROOM HISTORY", "history"), ("NEW IN THIS ROOM SINCE", "history"), ("ROOM HISTORY", "history"),
        ("EARLIER TEAMMATE REPLIES", "currentReplies"), ("TEAMMATE REPLIES TO THIS REQUEST", "currentReplies"), ("FOCUSED CONVERSATION", "currentReplies"),
        ("CURRENT REQUEST FROM", "currentMessage"),
        ("LATEST HOST CONTINUATION", "continuation"),
    ]
    static func split(_ text: String) -> [String: Int] {
        var sizes: [String: Int] = [:], current = "other"
        for line in text.components(separatedBy: "\n") {
            if let hit = starts.first(where: { line.hasPrefix($0.0) }) { current = hit.1 }
            sizes[current, default: 0] += line.utf8.count + 1
        }
        return sizes
    }
}

@main struct LeanBriefingMeasureTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        var failures = 0
        func check(_ ok: Bool, _ label: String) { print((ok ? "PASS " : "FAIL ") + label); if !ok { failures += 1 } }
        func wait(_ label: String, seconds: Double = 60, _ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < deadline else { throw nativeFailure("Timed out: " + label) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let fullSwitchKey = "silkwire.development.fullBriefingEveryTurn"
        let full = ProcessInfo.processInfo.environment["LEAN_MEASURE_FULL"] == "1"
        SilkwireDefaults.store.set(full, forKey: fullSwitchKey)
        defer { SilkwireDefaults.store.removeObject(forKey: fullSwitchKey) }
        let oldGrok = GrokSeat.current, oldBrief = AgentBriefing.folderOverride
        defer { GrokSeat.activate(oldGrok); AgentBriefing.folderOverride = oldBrief; UserIdentity.invalidate() }
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("LeanMeasure-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)

        // The user's bio, shared with this Project (About You).
        var profile = UserProfile()
        profile.preferredName = "Sam Rivera"
        profile.about = "I run two small print-and-ship shops and build tools for them on nights and weekends. I like plain answers first, detail after."
        profile.background = "Twenty years in retail operations; self-taught developer; comfortable with Swift and SQL, rusty with JavaScript."
        profile.roles = "Owner, operator, product lead"
        profile.skills = "Inventory, scheduling, bookkeeping basics, SwiftUI prototypes"
        profile.collaborationStyle = "Tell me what you'd do and why. Disagree out loud. Short status updates beat long essays. Ask before anything leaves the machine."
        profile.goals = "Ship the shift-swap app to both stores this quarter without breaking payroll exports."
        profile.timezone = "Central"; profile.workingHours = "Evenings, often past midnight"
        profile.shareIntroduction = true; profile.shareStory = true; profile.shareKnowledge = true; profile.shareWorkingTogether = true; profile.shareRhythm = true
        try AgentBriefing.save(profile)

        var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"; preferences.localOpenClawDisplayName = "Eve"
        var project = Project(); project.name = "Shift swap"; project.participants = ["claude", "codex", "eve", "grok"]; project.autoPlaceholder = false
        project.brief = String(repeating: "Project brief: the shift-swap app lets staff trade shifts with a manager's approval. Keep payroll exports byte-identical. Target macOS 15 and iOS 18. ", count: 8)
        let notes: [(String, String)] = [
            ("decision", "Swaps need a manager's approval before they show on the schedule."),
            ("decision", "Payroll export stays CSV with the existing column order."),
            ("preference", "Sam wants plain-English status first, details after."),
            ("decision", "No push notifications in version 1; email digest only."),
            ("unfinished", "The overtime warning rule still needs a decision on the 40-hour boundary."),
            ("done", "The schedule grid renders 7 days with sticky headers."),
            ("build", "Staging build 0.4.2 passed the shift-grid tests."),
            ("proposal", "Codex proposed caching the week view per store."),
        ]
        project.memory = notes.enumerated().map { MemoryNote(kind: $0.element.0, text: $0.element.1, author: ["Claude", "Codex", "Eve", "Grok"][$0.offset % 4], createdAt: Date(timeIntervalSinceNow: Double(-86_400 + $0.offset * 600))) }
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"; team.recipient = "claude,codex,eve,grok"
        // Earlier room history: 24 messages, the shape of a working evening.
        let speakers = [ReplyScroll.userAuthor, "Claude", "Codex", "Eve", "Grok"]
        team.messages = (0..<24).map { i in
            let author = speakers[i % speakers.count]
            let body = "Earlier message \(i + 1) from \(author): " + String(repeating: "we went over the swap approval flow, the manager queue, the payroll export columns and what the overtime warning should say. ", count: 4)
            return Message(author: author, text: body, state: author == ReplyScroll.userAuthor ? "sent" : "completed", requestId: "seed-\(i / speakers.count)", createdAt: Date(timeIntervalSinceNow: Double(-7200 + i * 60)))
        }
        try JSONEncoder().encode(ConversationWorkspace(activeID: team.id, conversations: [team], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))

        func replyText(_ who: String) -> (Int) -> String { { n in "\(who) reply \(n): " + String(repeating: "Here is my view on that, with one concrete next step and the risk I see. ", count: 5) } }
        let claude = MeasureSessionTeammate("claude", reply: replyText("Claude"))
        let codex = MeasureSessionTeammate("codex", reply: replyText("Codex"))
        let eve = MeasureGatewayTeammate(reply: replyText("Eve"))
        let grok = MeasureGrokTeammate(reply: replyText("Grok"))
        let env = WorkspaceEnvironment(staging: true, library: library)
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in
            switch agent { case "claude": return claude; case "codex": return codex; case "eve": return eve; default: return grok }
        }, environment: env, workspaceSandbox: env, sqlite: false)
        guard store.storageError == nil else { print("FAIL: library"); exit(1) }
        for (title, body) in [("Decisions", "Decision log: swaps need approval; payroll CSV order fixed; email digest only in v1."),
                              ("Release checklist", "Release checklist for the shift-swap app: export diff is empty, approval queue tested on both stores, staging build signed."),
                              ("Overtime rules", "Overtime warning: Texas has no daily overtime; weekly over 40 hours. Warn at 38.")] {
            guard case .saved = store.saveLibraryPage(id: UUID(), section: LibrarySection.shared.rawValue, title: title, body: body, baseRevision: nil) else { print("FAIL: fixture page"); exit(1) }
        }
        // The store keys Projects itself when it opens a library: share About You with the one it opened.
        if let opened = store.activeProject?.id { try AgentBriefing.setShared(true, project: opened) }
        await store.start()
        let everyone = ["claude", "codex", "eve", "grok"]
        try await wait("room connects") { !store.connecting && everyone.allSatisfy { store.seats[$0]?.state == "connected" } }

        let turns = [
            "Turn 1: where are we on the approval queue, and what's the next step for each of you?",
            "Turn 2: the export test failed on store two. Does anyone see why the column order could change?",
            "Turn 3: walk me through the release checklist before we tag 0.5.",
            "Turn 4: I updated my About You. Given that, how should status updates look from now on?",
            "Turn 5: thanks. Summarize what's left before Friday in one line each.",
        ]
        var marks: [[String: Int]] = []
        func counts() -> [String: Int] { ["claude": claude.sent.count, "codex": codex.sent.count, "eve": eve.sent.count, "grok": grok.sent.count] }
        func settled() -> Bool { !store.busy && store.conversation.messages.allSatisfy { !["queued", "streaming", "sending"].contains($0.state) } }
        for (index, text) in turns.enumerated() {
            if index == 3 {
                profile.goals = "Ship the shift-swap app to both stores this quarter. New: keep every status update to three bullets."
                try AgentBriefing.save(profile)
            }
            marks.append(counts())
            store.conversation.recipient = "claude,codex,eve,grok"; store.conversation.draft = text; store.send()
            try await wait("turn \(index + 1)") { settled() && counts().allSatisfy { $0.value > (marks.last?[$0.key] ?? 0) } }
            try await Task.sleep(for: .milliseconds(150))
        }
        marks.append(counts())

        // Per teammate, per turn: every dispatch's bytes, split by section.
        let connectors = ["claude": "claude-cli (resumable session)", "codex": "codex app-server (thread)", "eve": "openclaw gateway (local)", "grok": "grok live helper (ACP)"]
        var report: [String: Any] = [:], totals: [String: Int] = [:]
        for agent in everyone {
            var turnsOut: [[String: Any]] = []
            for turn in 0..<turns.count {
                let lower = marks[turn][agent] ?? 0, upper = marks[turn + 1][agent] ?? 0
                var sections: [String: Int] = [:], total = 0, prompt = 0, caps = 0, continuing: [Bool] = []
                for i in lower..<upper {
                    let text: String, capabilities: String, bytes: Int
                    if agent == "grok" { let s = grok.sent[i]; text = s.text; capabilities = s.capabilities; bytes = s.packet; continuing.append(s.continuing) }
                    else {
                        let s = (agent == "claude" ? claude.sent : agent == "codex" ? codex.sent : eve.sent)[i]
                        text = s.text; capabilities = s.capabilities; bytes = s.text.utf8.count + s.capabilities.utf8.count
                    }
                    total += bytes; prompt += text.utf8.count; caps += capabilities.utf8.count
                    for (key, value) in MeasureSections.split(text) { sections[key, default: 0] += value }
                    sections["capabilities", default: 0] += capabilities.utf8.count
                    if agent == "grok" { sections["grokPacketWrapper", default: 0] += bytes - text.utf8.count - capabilities.utf8.count }
                }
                var entry: [String: Any] = ["turn": turn + 1, "dispatches": upper - lower, "totalBytes": total, "promptBytes": prompt, "capabilitiesBytes": caps, "sections": sections]
                if agent == "grok" { entry["grokContinuingSession"] = continuing }
                turnsOut.append(entry)
                totals[agent, default: 0] += total
            }
            report[agent] = ["connector": connectors[agent]!, "turns": turnsOut, "totalBytes": totals[agent]!]
        }
        // LEAN_MEASURE_DUMP=/folder: every dispatch's exact prompt and capability text, for review.
        if let dump = ProcessInfo.processInfo.environment["LEAN_MEASURE_DUMP"].map({ URL(fileURLWithPath: $0) }) {
            try FileManager.default.createDirectory(at: dump, withIntermediateDirectories: true)
            for agent in everyone {
                let all: [(String, String)] = agent == "grok" ? grok.sent.map { ($0.text, $0.capabilities) } : (agent == "claude" ? claude.sent : agent == "codex" ? codex.sent : eve.sent).map { ($0.text, $0.capabilities) }
                for turn in 0..<turns.count {
                    for (k, i) in ((marks[turn][agent] ?? 0)..<(marks[turn + 1][agent] ?? 0)).enumerated() {
                        try ("=== PROMPT TEXT ===\n" + all[i].0 + "\n\n=== CAPABILITY SNAPSHOT (delivered alongside) ===\n" + all[i].1 + "\n").write(to: dump.appendingPathComponent("\(agent)-turn\(turn + 1)-dispatch\(k + 1).txt"), atomically: true, encoding: .utf8)
                    }
                }
            }
        }
        let revision = ProcessInfo.processInfo.environment["LEAN_MEASURE_REVISION"] ?? "unknown"
        let output: [String: Any] = [
            "revision": revision, "fullBriefingEveryTurn": full, "bytes": "UTF-8 bytes of prompt text + capability snapshot per dispatch (Grok: the whole packet its transport builds)",
            "scenario": ["teammates": everyone, "turns": turns, "seededHistoryMessages": 24, "projectBriefChars": (project.brief ?? "").count, "savedNotes": notes.count, "alexandriaPages": 3,
                         "aboutYouEditedBefore": 4, "mode": "sequential (claude, codex, eve, grok)"],
            "teammates": report, "totalBytes": totals.values.reduce(0, +),
        ]
        let data = try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys])
        let out = ProcessInfo.processInfo.environment["LEAN_MEASURE_OUT"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory.appendingPathComponent("lean-measure-\(UUID().uuidString).json")
        try data.write(to: out)
        print("WROTE " + out.path)
        for agent in everyone { print("\(agent): " + (report[agent] as! [String: Any])["turns"].map { ($0 as! [[String: Any]]).map { "\($0["totalBytes"]!)" }.joined(separator: " / ") }! + " bytes per turn") }
        check(everyone.allSatisfy { agent in (0..<turns.count).allSatisfy { (marks[$0 + 1][agent] ?? 0) > (marks[$0][agent] ?? 0) } }, "every teammate received every turn")
        store.shutdown()
        print(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
