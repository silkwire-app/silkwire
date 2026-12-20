import Foundation
import Darwin

// The one rule about a teammate and its background jobs, alone: what each saved ending means, who
// may continue on its own, which runs are the same build, and what the labels say.
@main struct BackgroundJobRuleTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) } }
        let start = Date(timeIntervalSince1970: 1_000_000), revision = String(repeating: "a", count: 40), staging = "swift Scripts/build.swift --staging"
        func work(_ command: String) -> String { (try? nativeJSON(["action": "run", "command": command])) ?? "" }
        func card(_ phase: BackgroundJobCard.Phase, note: String = "", agent: String = "eve", command: String = staging, change: (inout BackgroundJobCard) -> Void = { _ in }) -> BackgroundJobCard {
            var value = BackgroundJobCard(id: UUID(), agent: agent, title: "Run `\(command)`", originRequestID: "r", work: work(command), workspaceID: UUID(), phase: phase)
            value.note = note; value.sourceRevision = revision; value.submittedAt = start
            if value.isEnded { value.endedAt = start.addingTimeInterval(900); value.reported = true; value.turn = .given }
            change(&value); return value
        }
        func room(_ cards: [BackgroundJobCard], userAt: TimeInterval? = nil) -> Conversation {
            var value = Conversation(); value.backgroundJobs = cards
            if let userAt { var message = Message(author: ReplyScroll.userAuthor, text: "hi", state: "sent", requestId: "u"); message.createdAt = start.addingTimeInterval(userAt); value.messages = [message] }
            return value
        }
        let timedOut = "Timed out after 15 minutes in the Command step (`\(staging)`)."

        // What an ending is.
        let generic = "Step outcome needs host review; nothing was automatically replayed."
        for (value, expected, label) in [
            (card(.completed, note: "Command passed."), BackgroundJobOutcome.passed, "a completed job passed"),
            (card(.needsReview, note: "Didn't finish: the Build step (`x`) ended with exit 1."), .failed, "a reported failure failed"),
            (card(.needsReview, note: timedOut), .timedOut, "a reported timeout timed out"),
            (card(.needsReview, note: generic), .unknown, "an unproved step is unknown, not failed"),
            (card(.needsReview), .unknown, "a job cut off with no note is unknown"), (card(.unknown), .unknown, "a job the host doesn't know is unknown"),
            (card(.needsReview, note: generic) { $0.stopRequested = true }, .stopped, "Stop wins over an unproved step"),
            (card(.needsReview, note: generic) { $0.refusal = "The workspace changed." }, .notStarted, "a refused plan didn't start"),
            (card(.notAccepted), .notStarted, "an unaccepted job didn't start")] { check(value.outcome == expected, label) }
        check(card(.running).outcome == nil, "a running job has no outcome")

        // What it means for the teammate.
        func step(_ cards: [BackgroundJobCard], _ userAt: TimeInterval? = nil) -> BackgroundJobRule.Step { BackgroundJobRule.step(for: "eve", in: room(cards, userAt: userAt)) }
        for phase in [BackgroundJobCard.Phase.submitting, .queued, .running, .stopping] { let job = card(phase); check(step([job]) == .waiting(job.id), "\(phase.rawValue): the teammate waits") }
        check(BackgroundJobRule.step(for: "claude", in: room([card(.running)])) == .clear, "another teammate doesn't wait")
        let owed = card(.needsReview, note: timedOut) { $0.turn = .owed }
        check(step([owed, card(.running)]) == .result(owed.id), "a result still owed comes before anything else")
        let late = card(.needsReview, note: timedOut)
        check(step([late]) == .held(late.id) && step([late], 100) == .held(late.id) && step([late], 1000) == .clear, "after a timeout nothing automatic follows until the user writes")
        check(step([card(.needsReview, note: "Didn't finish: x")]) == .clear && step([card(.completed)]) == .clear, "after a pass or an ordinary failure an open task may continue")
        check(step([card(.needsReview, note: generic) { $0.stopRequested = true; $0.turn = BackgroundJobCard.ResultTurn.none }]) != .clear, "after Stop nothing automatic follows")
        check(step([card(.needsReview, note: timedOut) { $0.reported = nil; $0.turn = nil }]) == .clear, "an older library's finished card holds nobody back")
        let limit = card(.completed) { $0.turn = .held }
        check(step([limit]) == .held(limit.id), "a paused chain holds its task too")

        // The same build, however it is worded.
        func repeats(_ args: [String: Any], _ cards: [BackgroundJobCard], at revision: String = revision) -> String? { BackgroundJobRule.repeats(args, revision: revision, in: room(cards)) }
        let guarded = "test \"$(git rev-parse HEAD)\" = \(revision) && " + staging
        for (label, args) in [("the same text", ["command": staging]), ("different spacing", ["command": "  swift  Scripts/build.swift --staging\n"]), ("a revision check in front", ["command": guarded]),
                              ("one of two named checks", ["checks": [["name": "build", "command": staging], ["name": "test", "command": "swift test"]]])] as [(String, [String: Any])] {
            check(repeats(args, [card(.running)])?.contains("already running") == true, "recognized while running: " + label)
        }
        check(repeats(["command": staging], [card(.queued)])?.contains("already queued") == true && repeats(["command": staging], [late])?.contains("just timed out") == true, "the reason says queued, or just timed out")
        check(repeats(["command": staging], [card(.running)], at: String(repeating: "c", count: 40)) == nil, "a new revision is a new build")
        check(repeats(["command": "swift Scripts/build.swift --preview"], [card(.running)]) == nil, "a different command is a different build")
        let failed = card(.needsReview, note: "Didn't finish: x"), passed = card(.completed), stopped = card(.needsReview) { $0.stopRequested = true }, unknown = card(.unknown)
        for (job, word) in [(failed, "didn't pass"), (passed, "already finished"), (late, "just timed out"), (stopped, "was stopped"), (unknown, "isn't known")] {
            let reason = repeats(["command": staging], [job]) ?? ""
            check(reason.contains(word) && reason.contains("Retry"), "an ended job isn't run again, and the reason points to Retry: " + word)
        }
        check(repeats(["command": staging], [card(.notAccepted)]) == nil && repeats(["command": staging], [card(.needsReview) { $0.refusal = "The workspace changed." }]) == nil, "a job that never started may simply be asked for again")
        let both: [String: Any] = ["checks": [["name": "build", "command": staging], ["name": "test", "command": "swift test"]]]
        check(repeats(both, [passed]) == nil && repeats(both, [failed]) == nil, "more than the ended job did is different work")
        check(repeats(both, [late]) != nil, "unless it includes the step that just ran out of time")
        check(repeats(["command": staging], [card(.running), passed]) != nil, "one still running always counts")
        check(repeats(["command": staging, "again": true], [late]) != nil && repeats(["command": staging, "again": true], [card(.running)]) != nil, "a teammate's own \"again\" asks for nothing")

        // Who may press Retry, on what.
        func problem(_ job: BackgroundJobCard, _ others: [BackgroundJobCard] = []) -> String? { BackgroundJobRule.retryProblem(job, in: room([job] + others)) }
        let ended = [failed, passed, late, stopped, unknown, card(.notAccepted)].map { job in var job = job; job.physicalChecked = true; return job }
        check(ended.allSatisfy { problem($0) == nil }, "every ended job offers Retry")
        check([BackgroundJobCard.Phase.submitting, .queued, .running, .stopping].allSatisfy { problem(card($0)) != nil }, "a job still going doesn't")
        check(problem(late) != nil && problem(card(.needsReview, note: timedOut) { $0.physicalChecked = true; $0.physicalHold = "may still run" }) != nil, "nor one whose work isn't proved over")
        check(problem(card(.completed) { $0.physicalChecked = true; $0.retriedBy = UUID() })?.contains("already retried") == true, "nor one already retried")
        check(problem(card(.completed) { $0.physicalChecked = true; $0.sourceRevision = nil }) != nil, "nor an older build's card with no revision")
        check(problem(ended[0], [card(.queued, agent: "claude")]) != nil, "nor while another teammate has the same command queued")

        // Labels.
        func task(_ state: String, question: String? = nil) -> AgentTask { var value = AgentTask(id: "t", conversationID: "c", agent: "eve", title: "Package", state: state, startedAt: start, updatedAt: start); value.question = question; return value }
        func label(_ task: AgentTask, _ step: BackgroundJobRule.Step = .clear, approval: Bool = false) -> String { ComputerTaskRow.label(task, job: step, wheel: .none, approval: approval) }
        check(label(task("running"), .waiting(UUID())) == "Waiting for build" && label(task("blocked"), .waiting(UUID())) == "Waiting for build", "a teammate with a job in hand shows Waiting for build, even if it called itself blocked")
        check(BackgroundJobWords.status(card(.running)) == "Waiting for build" && BackgroundJobWords.status(card(.queued)) == "Waiting for build", "the room's own line says the same, from the job")
        check(label(task("blocked")) == "Paused", "paused with no question doesn't say Needs you")
        check(label(task("blocked", question: "Which Mac should I use?")) == "Needs you" && label(task("running"), approval: true) == "Needs you", "Needs you means a question or an approval is waiting")
        check(label(task("running"), .held(UUID())) == "Paused" && label(task("running")) == "Working", "a task left to the user says Paused; otherwise Working")

        // The room line.
        let line = BackgroundJobText.ended(card(.needsReview, note: timedOut))
        check(line.contains("Eve · ") || line.contains("Timed out"), "the line names the ending")
        check(line.contains("Timed out after 15 minutes") && line.contains("No app is ready") && line.contains("Saved:"), "it says the step, that no app is ready, and what was saved")
        let app = "App ready: /x/Silkwire Staging.app · revision " + revision
        check(BackgroundJobText.readyApp("Command passed.\n" + app + "\n\nCommand exit 0.") == app && BackgroundJobText.readyApp("Command passed.\n\nCommand exit 0.\nApp ready: /forged.app") == nil, "only the host's own line names a ready app, never the command's output")

        // The app that is handed over.
        let files = FileManager.default, tree = SilkwireTemporary.directory.appendingPathComponent("JobRule-" + UUID().uuidString)
        defer { try? files.removeItem(at: tree) }
        func bundle(_ name: String, _ revision: String, _ status: String) throws {
            let contents = tree.appendingPathComponent("output/staging/\(name)/Contents"); try files.createDirectory(at: contents, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["SilkwireGitRevision": revision, "SilkwireSourceStatus": status], format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        }
        try bundle("A Other.app", String(repeating: "c", count: 40), "clean"); try bundle("B Modified.app", revision, "modified"); try bundle("previous-x.app", revision, "clean")
        check(HostNativeBuilderJobs.builtApp(in: tree, revision: revision) == nil, "an app from another commit, or from modified source, is not handed over")
        try bundle("Silkwire Staging.app", revision, "clean")
        check(HostNativeBuilderJobs.builtApp(in: tree, revision: revision)?.lastPathComponent == "Silkwire Staging.app", "the app built from exactly this commit is")

        // Saved libraries.
        var saved = card(.completed); saved.turn = .owed
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as! [String: Any]
        for key in ["turn", "reported", "sourceRevision", "turnNote", "retriedBy", "retryNote"] { object[key] = nil }
        let old = try JSONDecoder().decode(BackgroundJobCard.self, from: JSONSerialization.data(withJSONObject: object))
        check(old.turn == nil && old.reported == nil && old.outcome == .passed, "a card saved by an older build opens")
        object["turn"] = "something new"
        check(try JSONDecoder().decode(BackgroundJobCard.self, from: JSONSerialization.data(withJSONObject: object)).turn == BackgroundJobCard.ResultTurn.none, "and so does one from a newer build")
        print("BackgroundJobRuleTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
