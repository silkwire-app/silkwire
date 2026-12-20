import Foundation
import AppKit
import Darwin

// grok-latency-2 (Dec 1): Grok's per-turn timing record, offline.
//
// - Real ConversationStore + NativeRoom (every room-level event: turn_start, helper_prepare_start,
//   helper_ready, settings_applied, sent_to_helper, helper_status, first_text, step_start/end,
//   reply_finished, posted) and the real GrokTurnLog writer.
// - The Grok seat is a fake helper at the transport boundary. Its transport-level lines
//   (helper_reused, session_ready, reply_timed_out) mirror the ones NativeGrokTransport writes;
//   the model check lines come from the REAL NativeGrokTransport.checkModelList, whose
//   `grok models` is a synthetic shell script.
// - No Grok CLI, provider, account, Keychain, network or real library. The pasteboard is never
//   touched (copyText is checked, not copyToPasteboard).
//
// grok-latency-3 (Dec 1) adds §7–§11: cleanup and Copy act only on files the logger made inside
// Logs/Grok Turns/ (planted folders, links and stranger files survive; Copy refuses them); exact
// event names on write and on copy; every field checked again before copying; Copy waits off the
// main thread. The fixture library is now set with `libraryForTesting` (records go in its
// Logs/Grok Turns/, the production layout), and §6 seeds old records with a logger header line,
// because cleanup now removes only records that begin with one.
//
// grok-latency-4 (Dec 1) adds §12: a turn writes only to the file it created. Something already
// at the record's name (a stranger's file, a FIFO), a first line that can't be written (a real
// write failure under a 1-byte file-size limit), and a record replaced after it was made (a
// stranger's file, a link, a FIFO) all stop logging for that turn and are left untouched; the log
// queue is never held, so Copy comes back and the next turn is recorded in full.

struct LogScript {
    var textDelay: Duration = .milliseconds(300)
    var finishDelay: Duration = .milliseconds(100)
    var postDelay: Duration = .milliseconds(100)
    var timeoutAfter: Duration? = nil
    /// Replies for successive dispatches of one turn (a READ_PROJECT marker makes a host step).
    var replies: [String] = []
}

@MainActor final class LogFakeGrok: NativeAgentTransport, GrokLiveSession {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let deliversCapabilities = true
    let requiresFreshTurnContext = false
    var turnLog: GrokTurnLog?
    /// The real transport class; only its model-list check is used (as applyTurnSetting does).
    let catalog = NativeGrokTransport()
    var script = LogScript()
    private(set) var liveSessionEpoch: String? = "fixture-epoch"
    var sends: [String: Int] = [:]
    var tookStart: [String: Date] = [:]
    static let canary = "REPLY-CANARY-7f3c"
    /// The fake that the room connected last (the seat's live transport).
    static weak var current: LogFakeGrok?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = ProviderIdentity(id: UUID().uuidString.lowercased(), started: false); identity = value; Self.current = self; return value
    }
    func prepareLiveSession() async throws {
        turnLog?.record(.helper_reused); turnLog?.record(.session_ready, ["how": "kept"])
    }
    func prepareTurn(_ setting: RoomTeammateSetting) async throws {
        catalog.turnLog = turnLog
        await catalog.checkModelList(for: setting)
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        try await prepareLiveSession()
        _ = try await sendLive(continuing: nil, epoch: nil, full: GrokTurnText(text: text, attachments: attachments), requestID: requestID, capabilities: capabilities)
    }
    func sendLive(continuing: GrokTurnText?, epoch: String?, full: GrokTurnText, requestID: String, capabilities: String) async throws -> GrokSentTurn {
        sends[requestID, default: 0] += 1
        let n = sends[requestID]!, script = self.script, log = turnLog
        let reply = n <= script.replies.count ? script.replies[n - 1] : "Synthetic reply " + Self.canary + " finished."
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.eventHandler?(.activity("Grok is replying through the managed helper."))
            if let timeout = script.timeoutAfter {
                try? await Task.sleep(for: timeout)
                log?.record(.reply_timed_out, ["limit": "idle"])
                self.eventHandler?(.finished(status: "unconfirmed", message: "Grok timed out waiting for progress. Delivery uncertain. Nothing was resent."))
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
            log?.recordOnce("progress" + String(n), .helper_first_progress)   // as the channel's first thought chunk does
            try? await Task.sleep(for: script.textDelay - .milliseconds(100))
            self.eventHandler?(.delta(reply))
            try? await Task.sleep(for: script.finishDelay)
            try? await Task.sleep(for: script.postDelay)
            self.eventHandler?(.replace(reply))
            self.eventHandler?(.finished(status: "completed", message: nil))
        }
        return GrokSentTurn(epoch: "fixture-epoch", continuing: false, bytes: full.text.utf8.count)
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Stopped.")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

@MainActor final class CopyBox { var text: String? }

@main struct GrokTurnLogTests {
    static var passed = 0, failed: [String] = []
    static func check(_ value: Bool, _ label: String) {
        if value { passed += 1; print("PASS " + label) } else { failed.append(label); print("FAIL " + label) }
    }
    static let promptCanary = "PROMPT-CANARY-91be"
    static let fileCanary = "secret-plan-CANARY.txt"

    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let base = SilkwireTemporary.directory.appendingPathComponent("grok-turn-log-" + UUID().uuidString)
        let tools = base.appendingPathComponent("tools"), logs = base.appendingPathComponent("Library/Logs/Grok Turns")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let modelList = tools.appendingPathComponent("grok")
        try """
        #!/bin/sh
        [ "$1" = models ] || exit 3
        d=${0%/*}
        echo run >> "$d/count"
        read mode < "$d/mode"
        case "$mode" in
          hang) exec /bin/sleep 600 ;;
          fail) exit 1 ;;
          ok) printf 'Default model: grok-fixture-model\\n* grok-fixture-model (default)\\n' ;;
        esac
        """.write(to: modelList, atomically: true, encoding: .utf8)
        chmod(modelList.path, 0o700)
        func setMode(_ mode: String) throws { try mode.write(to: tools.appendingPathComponent("mode"), atomically: true, encoding: .utf8) }
        func runs() -> Int { ((try? String(contentsOf: tools.appendingPathComponent("count"), encoding: .utf8)) ?? "").split(separator: "\n").count }
        NativeGrokTransport.modelListExecutableForTesting = modelList.path
        let fixtureLibrary = base.appendingPathComponent("Library")
        GrokTurnLog.libraryForTesting = fixtureLibrary
        defer { NativeGrokTransport.modelListExecutableForTesting = nil; GrokTurnLog.libraryForTesting = nil; GrokTurnLog.writeDelayForTesting = 0 }
        let oldBrief = AgentBriefing.folderOverride, oldSeat = GrokSeat.current
        AgentBriefing.folderOverride = base.appendingPathComponent("AboutYou")
        defer { AgentBriefing.folderOverride = oldBrief; GrokSeat.activate(oldSeat) }

        func events(_ request: String) -> [[String: Any]] {
            guard let file = GrokTurnLog.recordFileForTesting(request), let data = try? Data(contentsOf: file) else { return [] }
            return data.split(separator: 10).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
        }
        func names(_ list: [[String: Any]]) -> [String] { list.compactMap { $0["event"] as? String } }
        func ordered(_ list: [[String: Any]]) -> Bool {
            let ms = list.compactMap { $0["ms"] as? Int }; return ms.count == list.count && zip(ms, ms.dropFirst()).allSatisfy { $0 <= $1 }
        }

        // One synthetic Staging room with the fake Grok.
        var factoryCalls = 0
        var fakes: [LogFakeGrok] = []
        let library = base.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"; preferences.openFloor = false
        var project = Project(); project.name = "Synthetic Timing Project"; project.participants = ["grok"]
        var room = Conversation(); room.projectID = project.id; room.title = "Synthetic timing room"; room.recipient = "grok"; room.conversationRounds = 0
        room.teamOverrides = ["grok": RoomTeammateSetting(model: "grok-fixture-model", effort: "medium", speed: nil)]
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences); workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: library)
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in
            factoryCalls += 1; let fake = LogFakeGrok(); fakes.append(fake); return fake
        }, environment: environment, workspaceSandbox: environment, sqlite: false)
        store.completionHandler = { _ in }; store.builderCompletionHandler = {}
        func connected() async {
            let until = Date().addingTimeInterval(20)
            while store.connecting || store.seats["grok"]?.state != "connected" { if Date() > until { check(false, "room connects"); return }; try? await Task.sleep(for: .milliseconds(5)) }
        }
        await store.start(); await connected()
        /// Sends one turn and waits until its reply is final in the room. Returns (request, took ms).
        func turn(_ prompt: String = "Synthetic timing prompt " + promptCanary, during: ((String) async -> Void)? = nil) async -> (String, Double?) {
            store.conversation.draft = prompt
            store.send()
            guard let request = store.conversation.messages.last(where: { $0.author == "Jason" })?.requestId,
                  let replyID = store.conversation.messages.last(where: { $0.author == "Grok" && $0.requestId == request })?.id else { check(false, "send produced a Grok reply"); return ("", nil) }
            if let during { await during(request) }
            let until = Date().addingTimeInterval(30)
            while true {
                let m = store.conversation.messages.first { $0.id == replyID }
                if let m, ["completed", "failed", "unconfirmed", "interrupted", "cancelled"].contains(m.state), !store.busy {
                    return (request, m.startedAt.flatMap { s in m.finishedAt.map { $0.timeIntervalSince(s) * 1000 } })
                }
                if Date() > until { check(false, "reply settles"); return (request, nil) }
                try? await Task.sleep(for: .milliseconds(2))
            }
        }

        // 0. Codex's gap: a NEW connection asks `grok models` again after a failed check.
        try setMode("fail")
        var before = runs()
        let (r1, _) = await turn()
        check(runs() - before == 1, "turn 1: a model is saved and no list is known, so `grok models` runs once (it fails)")
        let e1 = events(r1)
        check(e1.contains { $0["event"] as? String == "model_check_end" && $0["outcome"] as? String == "failed" }, "turn 1's record says the model check failed")
        before = runs()
        let (r2, _) = await turn()
        check(runs() - before == 0, "turn 2, same connection: the failed check is not asked again")
        check(events(r2).contains { $0["event"] as? String == "model_check_skipped" && $0["reason"] as? String == "asked_this_connection" }, "turn 2's record says why the check was skipped")
        let callsBefore = factoryCalls, previousFake = LogFakeGrok.current
        store.disconnect(); store.connect(); await connected()
        print("INFO factory calls for the reconnect: \(factoryCalls - callsBefore)")
        check(factoryCalls > callsBefore && LogFakeGrok.current != nil && LogFakeGrok.current !== previousFake, "reconnecting connects a new Grok transport built for the new connection")
        before = runs()
        let (r3, _) = await turn()
        check(runs() - before == 1, "turn 3, NEW connection: `grok models` is asked again after the earlier failure")
        check(events(r3).contains { $0["event"] as? String == "model_check_start" }, "turn 3's record shows the fresh check")
        // The same transport object: connect() itself clears the once-per-connection flag. Its
        // helper launch fails here (no helper can start in the sealed test), after the reset.
        let fixture = try GrokHelperConfiguration.fixture(executable: modelList.path, root: try NativeTemporaryDirectory.createWorkspace())
        let same = NativeGrokTransport(configuration: fixture), setting = RoomTeammateSetting(model: "grok-fixture-model", effort: "medium", speed: nil)
        before = runs(); await same.checkModelList(for: setting); await same.checkModelList(for: setting)
        check(runs() - before == 1, "one transport: a failed check runs once, then is skipped")
        _ = try? await same.connect(nil, capabilities: "")
        before = runs(); await same.checkModelList(for: setting)
        check(runs() - before == 1, "one transport: connect() starts a new connection, and the check runs again")
        same.close()

        // 1. Zero tool steps: events in order, everything the turn did and nothing it didn't.
        // A fresh connection, so the model check runs (and succeeds) on its first turn.
        try setMode("ok")
        store.disconnect(); store.connect(); await connected()
        let (plain, _) = await turn()
        let p = events(plain)
        let expected = ["turn_start", "helper_prepare_start", "helper_reused", "session_ready", "helper_ready", "model_check_start", "model_check_end", "settings_applied", "sent_to_helper", "helper_status", "helper_first_progress", "first_text", "reply_finished", "posted"]
        check(names(p) == expected, "zero-step turn records exactly, in order: " + expected.joined(separator: " > ") + " (got " + names(p).joined(separator: " > ") + ")")
        check(ordered(p), "elapsed ms never goes backwards")
        check(p.first?["request"] as? String == plain.lowercased() && p.last?["status"] as? String == "completed", "the record names its request ID and ends with posted status=completed")
        let tookPlain = { () -> Double? in
            guard let first = p.first(where: { $0["event"] as? String == "sent_to_helper" })?["ms"] as? Int,
                  let text = p.first(where: { $0["event"] as? String == "first_text" })?["ms"] as? Int else { return nil }
            return Double(text - first)
        }()
        check((tookPlain ?? 0) >= 300 && (tookPlain ?? 999) < 450, "the helper's 300 ms text delay shows between sent_to_helper and first_text (\(tookPlain.map { String(Int($0)) } ?? "-") ms)")
        let (plain2, _) = await turn()
        check(events(plain2).contains { $0["event"] as? String == "model_check_skipped" && $0["reason"] as? String == "list_known" }, "a known list: the check is recorded as skipped (list_known)")

        // 2. Several tool steps in one turn: each step's start and end, three sends, one posted.
        let marker = #"<<READ_PROJECT {"action":"manual","tool":"room_search"}>>"#
        LogFakeGrok.current!.script.replies = [marker, marker]
        let (stepped, _) = await turn()
        LogFakeGrok.current!.script.replies = []
        let s = events(stepped), sn = names(s)
        let starts = sn.indices.filter { sn[$0] == "step_start" }, ends = sn.indices.filter { sn[$0] == "step_end" }, sends = sn.indices.filter { sn[$0] == "sent_to_helper" }
        print("INFO stepped turn: " + sn.joined(separator: " > "))
        check(starts.count == 2 && ends.count == 2 && sends.count == 3, "two host steps: two step_start, two step_end, three sent_to_helper")
        check(starts.count == 2 && ends.count == 2 && sends.count == 3 && sends[0] < starts[0] && starts[0] < ends[0] && ends[0] < sends[1] && sends[1] < starts[1] && starts[1] < ends[1] && ends[1] < sends[2], "each step starts after the reply that asked for it and ends before the next send")
        check(s.filter { $0["event"] as? String == "sent_to_helper" }.compactMap { $0["dispatch"] as? String } == ["1", "2", "3"], "sends are numbered by dispatch")
        check(s.filter { $0["event"] as? String == "step_start" }.allSatisfy { $0["kind"] as? String == "project_read" }, "steps are labelled by kind only")
        check(sn.filter { $0 == "posted" }.count == 1 && sn.last == "posted" && ordered(s), "one posted, last, times in order")

        // 3. A timeout: a partial record is on disk while the turn is still silent, and survives.
        LogFakeGrok.current!.script.timeoutAfter = .milliseconds(1500)
        var midway: [String] = []
        let (timed, _) = await turn { request in
            try? await Task.sleep(for: .milliseconds(700))
            // Read the file directly, as a crash or kill would leave it: no flush, no queue wait.
            let file = (try? FileManager.default.contentsOfDirectory(atPath: logs.path))?.first { $0.hasSuffix(request.lowercased() + ".jsonl") }
            let data = file.flatMap { try? Data(contentsOf: logs.appendingPathComponent($0)) } ?? Data()
            midway = data.split(separator: 10).compactMap { (try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])?["event"] as? String }
        }
        LogFakeGrok.current!.script.timeoutAfter = nil
        check(midway.first == "turn_start" && midway.contains("sent_to_helper") && midway.contains("helper_status") && !midway.contains("reply_finished") && !midway.contains("posted"), "mid-silence, the file already holds the turn up to its status (" + midway.joined(separator: " > ") + ")")
        let t = names(events(timed))
        check(Array(t.suffix(3)) == ["reply_timed_out", "reply_finished", "posted"] && !t.contains("first_text") && !t.contains("helper_first_progress"), "after the timeout the record ends reply_timed_out > reply_finished > posted, with no first_text (" + t.joined(separator: " > ") + ")")
        check(events(timed).last?["status"] as? String == "unconfirmed", "the timed-out turn is posted as unconfirmed")

        // 4. No content in any record: prompt, reply, model id, file name, path or home.
        _ = await turn("Please read " + fileCanary + " at " + base.path + " " + promptCanary)
        let all = (try? FileManager.default.contentsOfDirectory(atPath: logs.path)) ?? []
        var bytes = Data()
        for name in all { bytes += (try? Data(contentsOf: logs.appendingPathComponent(name))) ?? Data() }
        let text = String(decoding: bytes, as: UTF8.self)
        for needle in [promptCanary, LogFakeGrok.canary, "grok-fixture-model", fileCanary, base.path, NSHomeDirectory(), "READ_PROJECT", "room_search", "Grok is replying", "timed out waiting"] {
            check(!text.contains(needle), "no record contains \u{201C}\(needle.count > 40 ? String(needle.prefix(40)) + "…" : needle)\u{201D}")
        }
        var shapeOK = true
        for line in bytes.split(separator: 10) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { shapeOK = false; continue }
            for (key, value) in object where !["ms", "request", "at"].contains(key) {
                if GrokTurnLog.safe(key) == nil || GrokTurnLog.safe(value as? String ?? "") == nil { shapeOK = false }
            }
        }
        check(shapeOK && !bytes.isEmpty, "every field is a number, the request ID, the start time, or a [a-z0-9_] label")
        check(GrokTurnLog.safe("secret plan.txt") == nil && GrokTurnLog.safe("/Users/x") == nil && GrokTurnLog.safe("Hello") == nil && GrokTurnLog.safe("project_read") != nil, "the writer refuses anything that isn't a short lowercase label")
        let copy = await GrokTurnLog.copyText(for: plain)
        check(copy.hasPrefix("Grok reply timing · request " + plain.lowercased()) && copy.contains("ms  turn_start") && copy.contains("ms  posted  status=completed") && !copy.contains(promptCanary) && !copy.contains(LogFakeGrok.canary), "Copy timing text: header, one line per event, no content")
        check(await GrokTurnLog.copyText(for: UUID().uuidString).hasPrefix("No timing record for this reply."), "Copy timing for a reply with no record says so")

        // 5. Logging never delays the reply: every write held 400 ms on the log queue.
        var tooks: [Double] = []
        for delay in [0.0, 0.4] {
            GrokTurnLog.writeDelayForTesting = delay
            let (_, took) = await turn()
            tooks.append(took ?? -1)
        }
        GrokTurnLog.writeDelayForTesting = 0
        print("MEASURE took_ms write_delay_0=\(Int(tooks[0])) write_delay_400ms_per_event=\(Int(tooks[1]))")
        check(tooks.allSatisfy { $0 > 0 } && abs(tooks[1] - tooks[0]) < 150, "a reply takes the same time when every log write is held 400 ms (\(Int(tooks[0])) vs \(Int(tooks[1])) ms)")
        let (afterDelay, _) = await turn()
        let known = ["turn_start", "helper_prepare_start", "helper_reused", "session_ready", "helper_ready", "model_check_skipped", "settings_applied", "sent_to_helper", "helper_status", "helper_first_progress", "first_text", "reply_finished", "posted"]
        check(names(events(afterDelay)) == known, "after the held writes drain, records are complete and in order")

        // 6. Only the newest 50 records are kept; nothing else in the folder is touched.
        let keepBefore = Set(((try? FileManager.default.contentsOfDirectory(atPath: logs.path)) ?? []))
        func header(_ id: String) -> String { #"{"agent":"grok","at":"2000-01-01T00:00:00.000Z","event":"turn_start","ms":0,"request":""# + id + #""}"# + "\n" }
        func seed(_ stamp: String, _ id: String = UUID().uuidString.lowercased(), body: String? = nil) throws -> String {
            let name = stamp + "-" + id + ".jsonl"
            try Data((body ?? header(id)).utf8).write(to: logs.appendingPathComponent(name)); return name
        }
        for i in 0..<55 { _ = try seed(String(format: "20000101-%09d", i)) }
        try Data("keep me\n".utf8).write(to: logs.appendingPathComponent("notes.txt"))
        let (newest, _) = await turn()
        _ = GrokTurnLog.recordFileForTesting(newest)   // waits for the queue
        let left = (try? FileManager.default.contentsOfDirectory(atPath: logs.path)) ?? []
        let records = left.filter { $0.hasSuffix(".jsonl") }
        check(records.count == 50, "50 records kept (\(records.count))")
        check(left.contains("notes.txt") && records.contains { $0.hasSuffix(newest.lowercased() + ".jsonl") } && keepBefore.filter { $0.hasSuffix(".jsonl") }.allSatisfy { records.contains($0) }, "the oldest went first; the newest turn and other files stay")

        // 7. Cleanup removes only records the logger made. Plant, with record-shaped names older
        // than every record: a folder, a symbolic link and a hard link to record-shaped files
        // outside, a stranger file, and a file whose first line names another request.
        let fm = FileManager.default
        let outside = base.appendingPathComponent("outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        let outsideCanary = "OUTSIDE-CANARY-5d21"
        let folderID = UUID().uuidString.lowercased(), linkID = UUID().uuidString.lowercased(), hardID = UUID().uuidString.lowercased()
        let strangerID = UUID().uuidString.lowercased(), mismatchID = UUID().uuidString.lowercased()
        let plantedFolder = "19990101-000000001-" + folderID + ".jsonl"
        try fm.createDirectory(at: logs.appendingPathComponent(plantedFolder), withIntermediateDirectories: true)
        try Data(header(folderID).utf8).write(to: logs.appendingPathComponent(plantedFolder).appendingPathComponent("inside.jsonl"))
        let linkTarget = outside.appendingPathComponent("target.jsonl")
        let targetBody = header(linkID) + #"{"event":"posted","ms":5,"status":"completed"}"# + "\n" + outsideCanary + "\n"
        try Data(targetBody.utf8).write(to: linkTarget)
        let plantedLink = "19990101-000000002-" + linkID + ".jsonl"
        try fm.createSymbolicLink(atPath: logs.appendingPathComponent(plantedLink).path, withDestinationPath: linkTarget.path)
        let hardTarget = outside.appendingPathComponent("hard.jsonl")
        try Data(header(hardID).utf8).write(to: hardTarget)
        let plantedHard = "19990101-000000003-" + hardID + ".jsonl"
        check(link(hardTarget.path, logs.appendingPathComponent(plantedHard).path) == 0, "fixture: a hard link planted")
        let plantedStranger = try seed("19990101-000000004", strangerID, body: "a stranger's file, not a timing record " + outsideCanary + "\n")
        let plantedMismatch = try seed("19990101-000000005", mismatchID, body: header(UUID().uuidString.lowercased()))
        let planted = [plantedFolder, plantedLink, plantedHard, plantedStranger, plantedMismatch]
        let olderRecords = try (6...8).map { try seed(String(format: "19990101-%09d", $0)) }
        let (tidy, _) = await turn()
        _ = GrokTurnLog.recordFileForTesting(tidy)
        let afterTidy = Set((try? fm.contentsOfDirectory(atPath: logs.path)) ?? [])
        var isFolder: ObjCBool = false
        check(afterTidy.contains(plantedFolder) && fm.fileExists(atPath: logs.appendingPathComponent(plantedFolder).path, isDirectory: &isFolder) && isFolder.boolValue
              && fm.fileExists(atPath: logs.appendingPathComponent(plantedFolder).appendingPathComponent("inside.jsonl").path), "cleanup: a planted folder with a record's name survives, with what's inside it")
        check(afterTidy.contains(plantedLink) && (try? fm.destinationOfSymbolicLink(atPath: logs.appendingPathComponent(plantedLink).path)) == linkTarget.path
              && (try? String(contentsOf: linkTarget, encoding: .utf8)) == targetBody, "cleanup: a planted symbolic link survives, and the file it points to outside is untouched")
        var hardInfo = stat()
        check(afterTidy.contains(plantedHard) && stat(hardTarget.path, &hardInfo) == 0 && hardInfo.st_nlink == 2, "cleanup: a planted hard link survives (both names still there)")
        check(afterTidy.contains(plantedStranger) && afterTidy.contains(plantedMismatch) && afterTidy.contains("notes.txt"), "cleanup: a stranger file with a record's name, a file headed for another request, and notes.txt all survive")
        check(olderRecords.allSatisfy { !afterTidy.contains($0) }, "cleanup still removes the oldest records the logger made")
        let loggerRecords = afterTidy.filter { GrokTurnLog.isRecordName($0) && !planted.contains($0) }
        check(loggerRecords.count == 50 && loggerRecords.contains { $0.hasSuffix(tidy.lowercased() + ".jsonl") }, "50 logger records kept, the newest included (\(loggerRecords.count)); planted files aren't counted")

        // 8. Copy refuses anything the logger didn't make, and never follows a link.
        let refusal = "This reply's timing record wasn't copied"
        let viaLink = await GrokTurnLog.copyText(for: linkID)
        check(viaLink.hasPrefix(refusal) && !viaLink.contains(outsideCanary) && !viaLink.contains("posted"), "Copy refuses a symbolic link (nothing from its target is copied)")
        check(await GrokTurnLog.copyText(for: hardID).hasPrefix(refusal), "Copy refuses a hard link")
        check(await GrokTurnLog.copyText(for: folderID).hasPrefix(refusal), "Copy refuses a folder with a record's name")
        let stranger = await GrokTurnLog.copyText(for: strangerID)
        check(stranger.hasPrefix(refusal) && !stranger.contains(outsideCanary), "Copy refuses a stranger file with a record's name")
        check(await GrokTurnLog.copyText(for: mismatchID).hasPrefix(refusal), "Copy refuses a file whose first line names another request")
        // A link newer than a real record for the same reply: refused, with no fallback to the older file.
        let shadow = "29991231-235959999-" + plain.lowercased() + ".jsonl"
        try fm.createSymbolicLink(atPath: logs.appendingPathComponent(shadow).path, withDestinationPath: linkTarget.path)
        let shadowed = await GrokTurnLog.copyText(for: plain)
        check(shadowed.hasPrefix(refusal) && !shadowed.contains(outsideCanary), "Copy refuses a link planted as the newest record of a real reply")
        try fm.removeItem(atPath: logs.appendingPathComponent(shadow).path)
        check(await GrokTurnLog.copyText(for: plain).hasPrefix("Grok reply timing · request " + plain.lowercased()), "with the link gone, the real record copies again")

        // 9. Exact event names when writing; every field checked again when copying.
        let exactID = UUID().uuidString.lowercased()
        guard let exact = GrokTurnLog.begin(requestID: exactID, agent: "grok") else { check(false, "a record begins"); exit(1) }
        exact.record(named: "made_up_event")
        exact.record(named: "Prompt " + promptCanary)
        exact.record(named: "turn_start")
        exact.record(named: "first_text", ["dispatch": "1"])
        exact.record(.step_start, ["kind": "secret plan.txt", "path": "room", "dispatch": "1"])
        exact.record(.step_end, ["kind": "project_read", "ok": "maybe", "status": "Done!"])
        let written = events(exactID)
        check(names(written) == ["turn_start", "first_text", "step_start", "step_end"], "writing refuses an unknown event name, a non-name, and a second turn_start (got " + names(written).joined(separator: " > ") + ")")
        check(written.count == 4 && Set(written[2].keys) == ["event", "ms", "dispatch"] && Set(written[3].keys) == ["event", "ms", "kind"], "writing leaves out an undefined label and a value its label doesn't allow")
        check(GrokTurnLog.Event(rawValue: "made_up_event") == nil && GrokTurnLog.Event.allCases.count == 26, "the event names are a fixed list of 26")
        // Now lines Silkwire didn't write, appended straight to the file.
        let planted9 = [
            #"{"event":"made_up_event","ms":10}"#,
            #"{"event":"first_text","ms":11,"text":""# + promptCanary + #""}"#,
            #"{"event":"step_start","kind":"secret plan.txt","ms":12}"#,
            #"{"dispatch":1,"event":"sent_to_helper","ms":13}"#,
            #"{"event":"posted","ms":true}"#,
            #"{"event":"posted","ms":-5}"#,
            #"{"event":"turn_start","ms":0,"request":""# + exactID + #"","at":"2000-01-01T00:00:00.000Z"}"#,
            #"{"agent":"grok","event":"posted","ms":15}"#,
            "not json " + outsideCanary,
            #"{"event":"posted","ms":16,"status":"completed"}"#,
        ]
        if let file = GrokTurnLog.recordFileForTesting(exactID), let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile(); handle.write(Data((planted9.joined(separator: "\n") + "\n").utf8)); try? handle.close()
        } else { check(false, "fixture: the record can be appended to") }
        let checked = await GrokTurnLog.copyText(for: exactID)
        print("INFO copy of a tampered record:\n" + checked)
        let checkedLines = checked.split(separator: "\n").map(String.init)
        check(checkedLines.count == 7 && checkedLines[1].hasSuffix("ms  turn_start  agent=grok") && checkedLines[2].hasSuffix("ms  first_text  dispatch=1") && checkedLines[5].hasSuffix("16 ms  posted  status=completed"), "Copy keeps exactly the lines in Silkwire's form")
        check(checkedLines.last == "(9 lines left out: not in the form Silkwire writes)", "Copy leaves out each line with an unknown name, an undefined label, a disallowed value, a wrong type, a second header, or no JSON, and says how many")
        for needle in ["made_up", promptCanary, "secret", outsideCanary, "text="] { check(!checked.contains(needle), "the copy doesn't contain \u{201C}\(needle)\u{201D}") }

        // 10. A Logs or Grok Turns folder that is a link: nothing is written through it, Copy refuses.
        for (label, linkAt) in [("Grok Turns", ["Logs", "Grok Turns"]), ("Logs", ["Logs"])] {
            let library = base.appendingPathComponent("linked-" + linkAt.count.description)
            let elsewhere = base.appendingPathComponent("elsewhere-" + linkAt.count.description)
            try fm.createDirectory(at: elsewhere.appendingPathComponent("Grok Turns"), withIntermediateDirectories: true)
            try fm.createDirectory(at: library.appendingPathComponent(linkAt.dropLast().joined(separator: "/")), withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: library.appendingPathComponent(linkAt.joined(separator: "/")).path,
                                      withDestinationPath: linkAt.count == 2 ? elsewhere.appendingPathComponent("Grok Turns").path : elsewhere.path)
            let existing = UUID().uuidString.lowercased()
            try Data(header(existing).utf8).write(to: elsewhere.appendingPathComponent("Grok Turns/20000101-000000000-" + existing + ".jsonl"))
            GrokTurnLog.libraryForTesting = library
            let through = UUID().uuidString.lowercased()
            GrokTurnLog.begin(requestID: through, agent: "grok")?.record(.sent_to_helper, ["dispatch": "1"])
            GrokTurnLog.queue.sync {}
            let there = (try? fm.contentsOfDirectory(atPath: elsewhere.appendingPathComponent("Grok Turns").path)) ?? []
            check(there == ["20000101-000000000-" + existing + ".jsonl"], "\(label) is a link: no record is written through it, and nothing there is removed")
            check(await GrokTurnLog.copyText(for: existing).hasPrefix(refusal), "\(label) is a link: Copy refuses to read through it")
        }
        GrokTurnLog.libraryForTesting = fixtureLibrary

        // 11. Copy waits for that turn's queued writes, off the main thread.
        GrokTurnLog.writeDelayForTesting = 0.3
        let slowID = UUID().uuidString.lowercased()
        guard let slow = GrokTurnLog.begin(requestID: slowID, agent: "grok") else { check(false, "a record begins"); exit(1) }
        for event in [GrokTurnLog.Event.helper_prepare_start, .helper_ready, .settings_applied, .sent_to_helper, .helper_status, .first_text, .reply_finished, .posted] {
            slow.record(event, event == .posted ? ["status": "completed"] : ["dispatch": "1"])
        }
        let copyStarted = ContinuousClock.now
        let slowBox = CopyBox()
        Task { @MainActor in slowBox.text = await GrokTurnLog.copyText(for: slowID) }
        var ticks = 0, longest: Duration = .zero, last = ContinuousClock.now
        while slowBox.text == nil && ContinuousClock.now - copyStarted < .seconds(15) {
            try? await Task.sleep(for: .milliseconds(10))
            let now = ContinuousClock.now; longest = max(longest, now - last); last = now; ticks += 1
        }
        let waited = ContinuousClock.now - copyStarted
        let slowLines = (slowBox.text ?? "").split(separator: "\n")
        print("MEASURE copy_wait_ms=\(Int(waited / .milliseconds(1))) main_ticks=\(ticks) longest_main_gap_ms=\(Int(longest / .milliseconds(1)))")
        check(slowLines.count == 10 && slowLines.last?.hasSuffix("posted  status=completed") == true && waited >= .milliseconds(2400), "Copy waited for all 9 of the turn's queued writes (\(Int(waited / .milliseconds(1))) ms) and copied every event")
        check(ticks >= 100 && longest < .milliseconds(100), "the screen stays responsive while Copy waits: the main thread ran \(ticks) times, longest gap \(Int(longest / .milliseconds(1))) ms")
        // Control: waiting on the main thread, as ba0248f's Copy did (queue.sync), freezes it.
        slow.record(.record_full); slow.record(.record_full); slow.record(.record_full)
        let blockStarted = ContinuousClock.now
        GrokTurnLog.queue.sync {}
        let blocked = ContinuousClock.now - blockStarted
        GrokTurnLog.writeDelayForTesting = 0
        print("MEASURE control_main_thread_wait_ms=\(Int(blocked / .milliseconds(1)))")
        check(blocked >= .milliseconds(800), "control: the same wait done on the main thread blocks it for \(Int(blocked / .milliseconds(1))) ms")

        store.shutdown(); _ = await store.saveDurably()

        // 12. (grok-latency-4) One file per turn. Logging stops for a turn whose record can't be
        // created or whose first line can't be written; a turn appends only to the file it
        // created; a replacement is left untouched; and a refused write never holds the log queue,
        // so Copy and later turns' timing go on. (After the store is shut down: §12c lowers the
        // process file-size limit for a moment on the log queue.)
        GrokTurnLog.libraryForTesting = fixtureLibrary
        let missing = "No timing record for this reply"
        /// Holds the log queue until the returned semaphore is signalled (deterministic planting).
        func holdQueue(_ then: (@Sendable () -> Void)? = nil) -> DispatchSemaphore {
            let gate = DispatchSemaphore(value: 0)
            GrokTurnLog.queue.async { gate.wait(); then?() }
            return gate
        }
        /// Whether the log queue finishes everything queued so far within `seconds`.
        func drains(within seconds: Double) -> Bool {
            let done = DispatchSemaphore(value: 0)
            GrokTurnLog.queue.async { done.signal() }
            return done.wait(timeout: .now() + seconds) == .success
        }
        /// Copy, started now (queued behind every write so far), with a deadline. Nil: it didn't
        /// come back in time.
        func copyWithin(_ id: String, _ limit: Duration) async -> (text: String?, took: Duration) {
            let box = CopyBox(), started = ContinuousClock.now
            Task { @MainActor in box.text = await GrokTurnLog.copyText(for: id) }
            while box.text == nil && ContinuousClock.now - started < limit { try? await Task.sleep(for: .milliseconds(10)) }
            return (box.text, ContinuousClock.now - started)
        }
        /// A FIFO that would hold a writer forever: if the queue is stuck on it, open its read
        /// side so the suite can go on (only needed if the fix is missing).
        func release(_ fifo: URL) -> Bool {
            if drains(within: 0.2) { return false }
            let reader = open(fifo.path, O_RDONLY | O_NONBLOCK)
            var spins = 0
            while !drains(within: 0.5) && spins < 20 { spins += 1; var sink = [UInt8](repeating: 0, count: 4096); _ = read(reader, &sink, sink.count) }
            if reader >= 0 { close(reader) }
            return true
        }
        func contents(_ url: URL) -> Data? { try? Data(contentsOf: url) }
        func ms(_ d: Duration) -> Int { Int(d / .milliseconds(1)) }
        let strangerCanary = "STRANGER-CANARY-3a90\n"

        // 12a. Something already at the record's name (a stranger's regular file, own user, one
        // name): creating the record fails, logging stops, the file is never appended to.
        do {
            let id = UUID().uuidString.lowercased()
            let gate = holdQueue()
            guard let log = GrokTurnLog.begin(requestID: id, agent: "grok") else { check(false, "12a: a record begins"); exit(1) }
            let at = logs.appendingPathComponent(log.name)
            try Data(strangerCanary.utf8).write(to: at)
            log.record(.sent_to_helper, ["dispatch": "1"]); log.record(.first_text, ["dispatch": "1"]); log.record(.posted, ["status": "completed"])
            gate.signal()
            let (copied, took) = await copyWithin(id, .seconds(3))
            check(drains(within: 3), "12a: a stranger's file at the name: the log queue isn't held")
            check(contents(at) == Data(strangerCanary.utf8), "12a: creating the record failed, so logging stopped: the stranger's file is byte-identical (no event appended)")
            check(copied?.hasPrefix(refusal) == true && copied?.contains("STRANGER") == false, "12a: Copy refuses the stranger's file, in \(ms(took)) ms")
        }

        // 12b. A FIFO already at the record's name: creating fails, and no later event opens it
        // (opening a FIFO to write waits for a reader forever). Copy comes back.
        do {
            let id = UUID().uuidString.lowercased()
            let gate = holdQueue()
            guard let log = GrokTurnLog.begin(requestID: id, agent: "grok") else { check(false, "12b: a record begins"); exit(1) }
            let at = logs.appendingPathComponent(log.name)
            check(mkfifo(at.path, 0o600) == 0, "fixture: a FIFO planted at the record's name")
            log.record(.sent_to_helper, ["dispatch": "1"]); log.record(.posted, ["status": "completed"])
            gate.signal()
            let (copied, took) = await copyWithin(id, .seconds(3))
            let stuck = release(at)
            print("MEASURE fifo_at_name copy_ms=\(ms(took)) queue_was_stuck=\(stuck)")
            check(!stuck, "12b: a FIFO at the name: the log queue isn't held (no event opened it)")
            check(copied?.hasPrefix(refusal) == true, "12b: Copy comes back (\(ms(took)) ms) and refuses the FIFO")
            var info = stat()
            check(lstat(at.path, &info) == 0 && info.st_mode & S_IFMT == S_IFIFO, "12b: the FIFO is left where it was")
        }

        // 12c. The first line can't be written (a real write failure: the process file-size limit
        // is set to 1 byte on the log queue while the header is written, then restored): logging
        // stops, the empty file the turn made is removed, later events go nowhere, Copy says there
        // is no record.
        do {
            signal(SIGXFSZ, SIG_IGN)
            var found = rlimit(); getrlimit(RLIMIT_FSIZE, &found)
            let original = found
            let probe = base.appendingPathComponent("fsize-probe")
            final class Flag: @unchecked Sendable { var limitBit = false }
            let flag = Flag()
            let id = UUID().uuidString.lowercased()
            let before = Set((try? fm.contentsOfDirectory(atPath: logs.path)) ?? [])
            let gate = holdQueue {
                var low = original; low.rlim_cur = 1; setrlimit(RLIMIT_FSIZE, &low)
                // Fixture control: with the limit on, a 32-byte write really fails.
                let fd = open(probe.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
                let wrote = fd >= 0 ? [UInt8](repeating: 65, count: 32).withUnsafeBytes { write(fd, $0.baseAddress, 32) } : -2
                if fd >= 0 { close(fd) }
                flag.limitBit = wrote != 32
            }
            guard let log = GrokTurnLog.begin(requestID: id, agent: "grok") else { check(false, "12c: a record begins"); exit(1) }
            GrokTurnLog.queue.async { var restored = original; setrlimit(RLIMIT_FSIZE, &restored) }
            log.record(.sent_to_helper, ["dispatch": "1"]); log.record(.first_text, ["dispatch": "1"]); log.record(.posted, ["status": "completed"])
            gate.signal()
            let (copied, took) = await copyWithin(id, .seconds(3))
            var now = rlimit(); getrlimit(RLIMIT_FSIZE, &now)
            check(flag.limitBit && now.rlim_cur == original.rlim_cur, "fixture: the 1-byte limit made a real write fail on the log queue, and was restored")
            let after = Set((try? fm.contentsOfDirectory(atPath: logs.path)) ?? [])
            check(!after.contains(log.name) && GrokTurnLog.recordFileForTesting(id) == nil, "12c: the first line failed: the file the turn made is removed, and no later event (written after the limit was lifted) created or filled one")
            check(after.subtracting(before).isEmpty, "12c: nothing else appeared in Grok Turns")
            check(copied?.hasPrefix(missing) == true, "12c: Copy comes back (\(ms(took)) ms) and says there is no record")
        }

        // 12d. Replaced after it was created: the turn writes only to the file it made. Three
        // replacements at the name: a stranger's regular file, a link to a file outside, a FIFO.
        for kind in ["stranger file", "link", "FIFO"] {
            let id = UUID().uuidString.lowercased()
            guard let log = GrokTurnLog.begin(requestID: id, agent: "grok") else { check(false, "12d: a record begins"); exit(1) }
            log.record(.sent_to_helper, ["dispatch": "1"])
            check(drains(within: 3), "fixture: the \(kind) turn's first lines are written")
            let at = logs.appendingPathComponent(log.name), moved = logs.appendingPathComponent("moved-" + kind.replacingOccurrences(of: " ", with: "-") + ".txt")
            let original = contents(at)
            check(names(events(id)) == ["turn_start", "sent_to_helper"], "fixture: the \(kind) turn's record has its first two lines")
            try fm.moveItem(at: at, to: moved)
            let target = outside.appendingPathComponent("replacement-target-" + id + ".txt")
            switch kind {
            case "stranger file": try Data(strangerCanary.utf8).write(to: at)
            case "link": try Data(strangerCanary.utf8).write(to: target); try fm.createSymbolicLink(atPath: at.path, withDestinationPath: target.path)
            default: check(mkfifo(at.path, 0o600) == 0, "fixture: a FIFO planted in the record's place")
            }
            log.record(.first_text, ["dispatch": "1"]); log.record(.posted, ["status": "completed"])
            let (copied, took) = await copyWithin(id, .seconds(3))
            let stuck = kind == "FIFO" ? release(at) : !drains(within: 3)
            check(!stuck, "12d \(kind): the log queue isn't held")
            check(copied != nil, "12d \(kind): Copy comes back (\(ms(took)) ms)")
            switch kind {
            case "stranger file": check(contents(at) == Data(strangerCanary.utf8), "12d stranger file: the replacement is byte-identical (nothing appended)")
            case "link": check(contents(target) == Data(strangerCanary.utf8), "12d link: the link's target outside is byte-identical (nothing written through it)")
            default: var info = stat(); check(lstat(at.path, &info) == 0 && info.st_mode & S_IFMT == S_IFIFO, "12d FIFO: the FIFO is left where it was")
            }
            check(original != nil && contents(moved) == original, "12d \(kind): the turn's own file, moved aside, got nothing more either (it isn't at the record's name)")
            // Put the turn's own file back: logging stayed stopped for this turn.
            try fm.removeItem(at: at); try fm.moveItem(at: moved, to: at)
            log.record(.reply_finished, ["dispatch": "1", "status": "completed"])
            check(drains(within: 3) && contents(at) == original, "12d \(kind): once stopped, the turn writes nothing more, even with its own file back")
        }

        // 12e. After all of that, a new turn's timing is recorded in full.
        do {
            let id = UUID().uuidString.lowercased()
            let log = GrokTurnLog.begin(requestID: id, agent: "grok")
            log?.record(.sent_to_helper, ["dispatch": "1"]); log?.record(.posted, ["status": "completed"])
            check(names(events(id)) == ["turn_start", "sent_to_helper", "posted"], "12e: the next turn's record is written in full")
            let copied = await GrokTurnLog.copyText(for: id)
            check(copied.split(separator: "\n").count == 4 && copied.hasSuffix("posted  status=completed"), "12e: and copies in full")
        }
        try? FileManager.default.removeItem(at: base)
        print("RESULT \(passed) passed, \(failed.count) failed")
        for label in failed { print("FAILED " + label) }
        exit(failed.isEmpty ? 0 : 1)
    }
}
