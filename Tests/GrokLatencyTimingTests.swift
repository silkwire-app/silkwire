import Foundation
import AppKit
import Darwin

// grok-latency-1 (Dec 1): where the time in Grok's "took" label goes.
//
// Offline only. No Grok CLI, no provider, no account, no Keychain, no network, no real library.
// - The Grok seat is a fake helper at the transport boundary (LatencyFakeGrok): the real
//   ConversationStore and NativeRoom drive it exactly as they drive NativeGrokTransport
//   (started -> prepareLiveSession -> prepareTurn -> sendLive -> events -> finished).
// - Its prepareTurn runs the REAL NativeGrokTransport model-list check (checkModelList), whose
//   `grok models` command is a synthetic shell script (modelListExecutableForTesting). The
//   command, folder, environment and 15 s bound are the production ones.
// - Every turn holds the prompt text, model, effort and speed constant.
// - Logged: event names and millisecond offsets only. Never prompt or reply text, never secrets.
//
// It runs unchanged against the measurement seam (before) and the fix (after). The model-list
// repeat checks are expected to FAIL on the seam commit and PASS on the fix; every interval
// check must pass on both.

/// The fake helper's knobs. Durations are scaled down; the model-list check is real time.
struct LatencyScript {
    var launch: Duration = .milliseconds(400)        // helper launch + sign-in + session (first turn only)
    var textDelay: Duration = .milliseconds(600)     // immediate status, then this long to first text
    var finishDelay: Duration = .milliseconds(300)   // first text to the helper's completed reply
    var postDelay: Duration = .milliseconds(500)     // completed reply to Silkwire posting it
    var timeoutAfter: Duration? = nil                // status, then a timed-out ending (no text)
}

@MainActor final class LatencyFakeGrok: NativeAgentTransport, GrokLiveSession {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let deliversCapabilities = true
    let requiresFreshTurnContext = false
    /// Never connected: only its model-list check is used, as applyTurnSetting uses it.
    let catalog = NativeGrokTransport()
    var script = LatencyScript()
    private(set) var liveSessionEpoch: String?
    private var helperUp = false
    private var pending: [String: Date] = [:]
    var marks: [String: [String: Date]] = [:]
    var sends: [String: Int] = [:]
    var settings: [RoomTeammateSetting] = []
    static let reply = "Synthetic latency reply, first part. Synthetic latency reply, second part."
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = ProviderIdentity(id: UUID().uuidString.lowercased(), started: false); identity = value; return value
    }
    func prepareLiveSession() async throws {
        pending = [:]
        if !helperUp {
            pending["helper_launch"] = Date()
            try await Task.sleep(for: script.launch)
            helperUp = true; liveSessionEpoch = "fixture-epoch"
        }
        pending["session_ready"] = Date()
    }
    func prepareTurn(_ setting: RoomTeammateSetting) async throws {
        settings.append(setting)
        pending["model_list_start"] = Date()
        await catalog.checkModelList(for: setting)
        pending["model_list_end"] = Date()
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        try await prepareLiveSession()
        _ = try await sendLive(continuing: nil, epoch: nil, full: GrokTurnText(text: text, attachments: attachments), requestID: requestID, capabilities: capabilities)
    }
    func sendLive(continuing: GrokTurnText?, epoch: String?, full: GrokTurnText, requestID: String, capabilities: String) async throws -> GrokSentTurn {
        sends[requestID, default: 0] += 1
        var turn = pending; turn["prompt_submitted"] = Date()
        marks[requestID] = turn
        let script = self.script
        Task { @MainActor [weak self] in
            guard let self else { return }
            // The immediate helper status (NativeGrokTransport emits this activity before reply text).
            self.marks[requestID]?["helper_status"] = Date()
            self.eventHandler?(.activity("Grok is replying through the managed helper."))
            if let timeout = script.timeoutAfter {
                try? await Task.sleep(for: timeout)
                self.marks[requestID]?["helper_timed_out"] = Date()
                self.eventHandler?(.finished(status: "unconfirmed", message: "Grok timed out waiting for progress. Delivery uncertain. Nothing was resent."))
                return
            }
            try? await Task.sleep(for: script.textDelay)
            let half = Self.reply.index(Self.reply.startIndex, offsetBy: Self.reply.count / 2)
            self.marks[requestID]?["first_text"] = Date()
            self.eventHandler?(.delta(String(Self.reply[..<half])))
            try? await Task.sleep(for: script.finishDelay)
            self.eventHandler?(.delta(String(Self.reply[half...])))
            self.marks[requestID]?["reply_finished"] = Date()
            try? await Task.sleep(for: script.postDelay)
            self.marks[requestID]?["posted"] = Date()
            self.eventHandler?(.replace(Self.reply))
            self.eventHandler?(.finished(status: "completed", message: nil))
        }
        return GrokSentTurn(epoch: "fixture-epoch", continuing: false, bytes: full.text.utf8.count)
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Stopped.")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

/// The other speaker Grok waits behind.
@MainActor final class LatencyFakeSpeaker: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var delay: Duration = .milliseconds(1200)
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = ProviderIdentity(id: UUID().uuidString.lowercased(), started: false); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        let delay = self.delay
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            self?.eventHandler?(.delta("Synthetic speaker reply."))
            self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Stopped.")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

@main struct GrokLatencyTimingTests {
    static var passed = 0, failed: [String] = []
    static func check(_ value: Bool, _ label: String) {
        if value { passed += 1; print("PASS " + label) } else { failed.append(label); print("FAIL " + label) }
    }
    static func ms(_ a: Date?, _ b: Date?) -> Double? { guard let a, let b else { return nil }; return b.timeIntervalSince(a) * 1000 }
    static func cell(_ value: Double?) -> String { value.map { String(format: "%.0f", $0) } ?? "-" }

    /// The synthetic `grok models`. Each run appends one line to `count`; `mode` picks hang
    /// (killed at the deadline), hang-ignore-term (survives SIGTERM until SIGKILL), fail or ok.
    static func makeModelList(in folder: URL) throws -> URL {
        let path = folder.appendingPathComponent("grok")
        try """
        #!/bin/sh
        d=${0%/*}
        echo run >> "$d/count"
        read mode < "$d/mode"
        case "$mode" in
          hang) exec /bin/sleep 600 ;;
          hang-ignore-term) trap '' TERM; /bin/sleep 600 ;;
          fail) exit 1 ;;
          ok) printf 'Default model: grok-fixture-model\\n* grok-fixture-model (default)\\n- grok-fixture-model-fast\\n' ;;
        esac
        """.write(to: path, atomically: true, encoding: .utf8)
        chmod(path.path, 0o700)
        return path
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let base = SilkwireTemporary.directory.appendingPathComponent("grok-latency-" + UUID().uuidString)
        let tools = base.appendingPathComponent("tools")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let modelList = try makeModelList(in: tools)
        func setMode(_ mode: String) throws { try mode.write(to: tools.appendingPathComponent("mode"), atomically: true, encoding: .utf8) }
        func runs() -> Int { ((try? String(contentsOf: tools.appendingPathComponent("count"), encoding: .utf8)) ?? "").split(separator: "\n").count }
        NativeGrokTransport.modelListExecutableForTesting = modelList.path
        defer { NativeGrokTransport.modelListExecutableForTesting = nil }
        let oldBrief = AgentBriefing.folderOverride, oldSeat = GrokSeat.current
        AgentBriefing.folderOverride = base.appendingPathComponent("AboutYou")
        defer { AgentBriefing.folderOverride = oldBrief; GrokSeat.activate(oldSeat) }
        print("INFO revision-under-test: see command.txt; prompt, model, effort and speed held constant; provider contact: never reported by the fake helper (unknown)")

        // 1. The model-list command's own bound, measured through the production call.
        for mode in ["fail", "ok", "hang", "hang-ignore-term"] {
            try setMode(mode)
            let probe = NativeGrokTransport(), before = runs(), start = Date()
            await probe.checkModelList(for: RoomTeammateSetting(model: "grok-fixture-model", effort: "medium", speed: nil))
            let took = Date().timeIntervalSince(start) * 1000
            print("MEASURE model_list_single mode=\(mode) elapsed_ms=\(cell(took)) runs=\(runs() - before)")
            switch mode {
            case "hang": check(took >= 15_000 && took < 16_500, "a hung `grok models` returns at its 15 s bound (\(cell(took)) ms), not later")
            case "hang-ignore-term": check(took >= 16_900 && took < 18_500, "a hung `grok models` that ignores SIGTERM returns at 15 s + the 2 s SIGKILL grace (\(cell(took)) ms)")
            default: check(took < 1_500, "`grok models` mode \(mode) returns promptly (\(cell(took)) ms)")
            }
        }

        // 2. Rooms. Each scenario is a fresh synthetic library and a fresh connection.
        struct Scenario { var name: String; var behind: Bool; var model: String?; var mode: String; var turns: Int; var timeout = false }
        let scenarios = [
            Scenario(name: "alone-model-set-list-hangs", behind: false, model: "grok-fixture-model", mode: "hang", turns: 3),
            Scenario(name: "behind-speaker-model-set-list-hangs", behind: true, model: "grok-fixture-model", mode: "hang", turns: 3),
            Scenario(name: "alone-default-model-list-hangs", behind: false, model: nil, mode: "hang", turns: 3),
            Scenario(name: "alone-model-set-list-ok", behind: false, model: "grok-fixture-model", mode: "ok", turns: 3),
            Scenario(name: "alone-timeout-no-resend", behind: false, model: "grok-fixture-model", mode: "fail", turns: 2, timeout: true),
        ]
        let columns = ["queued", "started", "helper_launch", "session_ready", "model_list_start", "model_list_end", "prompt_submitted", "helper_status", "status_visible", "first_text", "text_visible", "reply_finished", "posted", "in_chat", "finished_at"]
        print("TABLE scenario,turn,request," + columns.map { $0 + "_ms" }.joined(separator: ",") + ",model_list_runs,sends,took_label,took_ms,provider_contact")
        var tookByScenario: [String: [Double]] = [:]
        for scenario in scenarios {
            try setMode(scenario.mode)
            let library = base.appendingPathComponent("library-" + scenario.name)
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"; preferences.openFloor = false
            var project = Project(); project.name = "Synthetic Latency Project"; project.participants = scenario.behind ? ["claude", "grok"] : ["grok"]
            // Fixed reply order: the default rotating order would put Grok first on even turns.
            project.replyOrder = "fixed"
            var room = Conversation(); room.projectID = project.id; room.title = "Synthetic latency room"
            room.recipient = scenario.behind ? "claude,grok" : "grok"; room.conversationRounds = 0
            if let model = scenario.model { room.teamOverrides = ["grok": RoomTeammateSetting(model: model, effort: "medium", speed: nil)] }
            else { room.teamOverrides = ["grok": RoomTeammateSetting(model: nil, effort: "medium", speed: nil)] }
            var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences); workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
            var grok: LatencyFakeGrok?
            let environment = WorkspaceEnvironment(staging: true, library: library)
            let store = ConversationStore(directory: library, transportFactory: { agent, _ in
                if agent == "grok" { let fake = LatencyFakeGrok(); if scenario.timeout { fake.script.timeoutAfter = .milliseconds(700) }; grok = fake; return fake }
                return LatencyFakeSpeaker()
            }, environment: environment, workspaceSandbox: environment, sqlite: false)
            store.completionHandler = { _ in }; store.builderCompletionHandler = {}
            await store.start()
            let until = Date().addingTimeInterval(20)
            while store.connecting || project.participants.contains(where: { store.seats[$0]?.state != "connected" }) {
                guard Date() < until else { check(false, scenario.name + ": room connects"); break }
                try await Task.sleep(for: .milliseconds(5))
            }
            guard let fake = grok else { check(false, scenario.name + ": Grok seat created"); continue }
            for turn in 1...scenario.turns {
                let ask = "Synthetic constant latency prompt."
                let runsBefore = runs()
                if scenario.timeout, turn == 2 { fake.script.timeoutAfter = nil }
                store.conversation.draft = ask
                store.send()
                guard let request = store.conversation.messages.last(where: { $0.author == "Jason" })?.requestId,
                      let replyID = store.conversation.messages.last(where: { $0.author == "Grok" && $0.requestId == request })?.id else { check(false, scenario.name + ": send produced a queued Grok reply"); break }
                func reply() -> Message? { store.conversation.messages.first { $0.id == replyID } }
                // The queued reply's createdAt is rewritten when its first words arrive
                // (placeFirstWords), so the queued time is read now, at Send.
                var seen: [String: Date] = ["queued": reply()?.createdAt ?? Date()]
                let deadline = Date().addingTimeInterval(60)
                while true {
                    let now = Date(), m = reply()
                    if seen["status_visible"] == nil, store.seats["grok"]?.activity == "Grok is replying through the managed helper." { seen["status_visible"] = now }
                    if seen["text_visible"] == nil, !(m?.text ?? "").isEmpty { seen["text_visible"] = now }
                    if let m, ["completed", "failed", "unconfirmed", "interrupted", "cancelled"].contains(m.state) { seen["in_chat"] = now; break }
                    guard now < deadline else { check(false, scenario.name + " turn \(turn): reply settles"); break }
                    try await Task.sleep(for: .milliseconds(1))
                }
                // Let the room finish; a timed-out turn must not come back as a second send.
                let settle = Date().addingTimeInterval(scenario.timeout && turn == 1 ? 2 : 0.3)
                while store.busy || Date() < settle { try await Task.sleep(for: .milliseconds(5)); if Date() > settle.addingTimeInterval(20) { break } }
                guard let m = reply() else { continue }
                var at = fake.marks[request] ?? [:]
                at["started"] = m.startedAt; at["finished_at"] = m.finishedAt
                for (k, v) in seen { at[k] = v }
                let zero = at["queued"]
                let modelRuns = runs() - runsBefore, sends = fake.sends[request] ?? 0
                let took = ms(m.startedAt, m.finishedAt)
                if let took { tookByScenario[scenario.name, default: []].append(took) }
                let row = [scenario.name, String(turn), String(request.prefix(8))] + columns.map { cell(ms(zero, at[$0])) } + [String(modelRuns), String(sends), m.replyDurationLabel ?? "-", cell(took), "unknown"]
                print("TABLE " + row.joined(separator: ","))
                let label = scenario.name + " turn \(turn)"
                check(sends == 1, label + ": the prompt went to the helper exactly once (\(sends))")
                check(fake.settings.last == RoomTeammateSetting(model: scenario.model, effort: "medium", speed: nil), label + ": model, effort and speed reached the seat unchanged")
                // Where the "took" timer starts and stops.
                check((ms(at["started"], at["session_ready"]) ?? -1) >= 0 && (ms(at["started"], at["helper_launch"] ?? at["session_ready"]) ?? 999) < 150, label + ": took starts at the room's started event, before helper launch")
                if scenario.timeout && turn == 1 {
                    check(m.state == "unconfirmed" && (m.detail ?? "").contains("Nothing was resent"), label + ": a timed-out reply stays unconfirmed and says nothing was resent")
                    check((ms(at["helper_status"], at["finished_at"]) ?? -1) >= 700, label + ": took runs to the timeout's finished event")
                    continue
                }
                check((ms(at["posted"], at["finished_at"]) ?? 999) >= 0 && (ms(at["posted"], at["finished_at"]) ?? 999) < 150, label + ": took stops at the finished event right after posting")
                // Each injected delay lands in its own interval.
                if turn == 1 {
                    let launch = ms(at["helper_launch"], at["session_ready"]) ?? -1
                    check(launch >= 400 && launch < 650, label + ": helper launch delay is in launch -> session ready (\(cell(launch)) ms)")
                } else {
                    check(at["helper_launch"] == nil, label + ": helper reused, no launch")
                }
                let status = ms(at["prompt_submitted"], at["helper_status"]) ?? 999
                check(status < 100, label + ": immediate status follows prompt submission (\(cell(status)) ms)")
                let text = ms(at["helper_status"], at["first_text"]) ?? -1
                check(text >= 600 && text < 850, label + ": text delay is in status -> first text (\(cell(text)) ms)")
                let post = ms(at["reply_finished"], at["posted"]) ?? -1
                check(post >= 500 && post < 750, label + ": posting delay is in reply finished -> posted (\(cell(post)) ms)")
                let chat = ms(at["reply_finished"], at["in_chat"]) ?? -1
                check(chat >= 500, label + ": the reply is not complete in chat before it is posted (\(cell(chat)) ms)")
                let list = ms(at["model_list_start"], at["model_list_end"]) ?? -1
                if modelRuns > 0, scenario.mode == "hang" { check(list >= 15_000 && list < 16_500, label + ": a hung model-list check costs its 15 s bound inside took (\(cell(list)) ms)") }
                if modelRuns == 0 { check(list < 100, label + ": no model-list check ran, so none was waited on (\(cell(list)) ms)") }
                let waited = ms(at["queued"], at["started"]) ?? -1
                if scenario.behind { check(waited >= 1200, label + ": waiting behind the other speaker is in queued -> started (\(cell(waited)) ms), not in took") }
                else { check(waited < 1000, label + ": Grok alone starts promptly (\(cell(waited)) ms)") }
                // The model-list check repeats only if nothing remembers it (the fix's target).
                if scenario.mode == "hang", scenario.model != nil, turn > 1 {
                    check(modelRuns == 0, label + ": a failed model-list check is not repeated on a later turn of the same connection (ran \(modelRuns))")
                }
                if scenario.model == nil {
                    check(modelRuns == 0, label + ": with no model chosen the model list is not checked (ran \(modelRuns))")
                }
            }
            if scenario.timeout { check(fake.sends.values.allSatisfy { $0 == 1 } && fake.sends.count == 2, scenario.name + ": two turns, two sends, no resend after the timeout") }
            store.shutdown(); _ = await store.saveDurably()
        }
        for (name, values) in tookByScenario.sorted(by: { $0.key < $1.key }) {
            print("MEASURE took_ms scenario=\(name) " + values.map(cell).joined(separator: " "))
        }
        if let alone = tookByScenario["alone-model-set-list-hangs"], let behind = tookByScenario["behind-speaker-model-set-list-hangs"], alone.count == behind.count {
            check(zip(alone, behind).allSatisfy { abs($0 - $1) < 500 }, "Grok's took is the same alone and behind another speaker, turn by turn")
        }
        try? FileManager.default.removeItem(at: base)
        print("RESULT \(passed) passed, \(failed.count) failed")
        for label in failed { print("FAILED " + label) }
        exit(failed.isEmpty ? 0 : 1)
    }
}
