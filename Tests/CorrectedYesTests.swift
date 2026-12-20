import Foundation
import AppKit

// Scenario 4b of the memory recovery proof, brought over from c206e898 with only the test support it needs
// (that file's name is MemoryRecoveryProofTests; the rest of the proof stays there): Silkwire asks whether a
// newer decision replaces the user's own correction, and the user clicks Yes.
//
// Everything is made through the store's own save paths in a library that starts empty: the Project, the
// room, REMEMBER notes from scripted teammates, the user's correction and the user's click, Undo time
// included. Every look at the library is a new process. Every check reads the saved Project and room, or the
// exact text a teammate's transport was asked to send. Disposable libraries and scripted seats only.
//
// After 4b, the same Yes for corrections of every length ("CY" below): one correction, a chain of five
// versions, a chain whose newer decision goes back to the first version's idea, and a one-on-one's own
// chain. Each library goes through: made, opened again, Yes undone within its Undo time, Yes while the
// library can't be saved, Yes, opened again, every old version said again by a teammate, opened again, the
// newer decision forgotten, opened again. A Yes while teammates wait to speak is compared with an ordinary
// decision's. The correction's page renamed
// first, and two versions of the newer decision, have shorter runs. In a library of its own, every teammate tries to do it without
// the user, and the user answers “No, keep both”.

@MainActor final class MRPRecorder {
    static var sent: [(agent: String, text: String)] = []
    /// A scripted reply for (agent, how many sends it has had this turn), or nil for "Noted."
    static var reply: ((String, Int) -> String?)?
    static var turnStart: [String: Int] = [:]
    static func sends(_ agent: String) -> [String] { sent.filter { $0.agent == agent }.map(\.text) }
    static func begin() { turnStart = Dictionary(grouping: sent, by: \.agent).mapValues(\.count) }
}
/// Grok's shape: proves nothing about its session, so every turn is sent in full.
@MainActor class MRPSeat: NativeAgentTransport {
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    init(_ agent: String) { self.agent = agent }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        MRPRecorder.sent.append((agent, text))
        let nth = MRPRecorder.sends(agent).count - (MRPRecorder.turnStart[agent] ?? 0)
        let words = MRPRecorder.reply?(agent, nth) ?? "Noted."
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(3))
            self?.eventHandler?(.delta(words)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() { identity = nil }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}
/// Claude's and Codex's shape: proves its live session.
@MainActor final class MRPSession: MRPSeat, NativeContextRetention {
    let epoch = UUID().uuidString
    var retainedContextEpoch: String? { identity == nil ? nil : epoch }
}

enum MRP {
    static let names = ["claude": "Claude", "codex": "Codex", "grok": "Grok"]
    static let running = String(repeating: "a1", count: 20)
    static let scrap = "Scrap the welcome card animation.", backOn = "Welcome card animation is back on."
}

/// One correction chain, oldest version first, and the newer decision a teammate then saves.
enum CY {
    struct Case { var versions: [String]; var newer: String; var isPrivate = false }
    static let cases: [String: Case] = [
        "one": Case(versions: ["Welcome card animation plans are still open.", MRP.scrap], newer: MRP.backOn),
        "chain": Case(versions: ["Welcome card animation plans are still open.", "The welcome card animation runs on every launch.", "The welcome card animation runs once a week.",
                                 "The welcome card animation waits for the headline.", MRP.scrap], newer: MRP.backOn),
        "return": Case(versions: ["Welcome card animation is on for Beta 17.", "The welcome card animation runs once a week.", MRP.scrap], newer: "Welcome card animation is back on for Beta 17."),
        "private": Case(versions: ["Welcome card animation plans are still open.", "The welcome card animation runs once a week.", MRP.scrap], newer: MRP.backOn, isPrivate: true),
        "midturn": Case(versions: ["Welcome card animation plans are still open.", "The welcome card animation runs once a week.", MRP.scrap], newer: MRP.backOn),
        "renamed": Case(versions: ["Welcome card animation plans are still open.", MRP.scrap], newer: MRP.backOn),
        "versions": Case(versions: ["Welcome card animation plans are still open.", MRP.scrap], newer: MRP.backOn),
        /// Nothing corrected: an ordinary decision, for what a running turn keeps after an ordinary Yes.
        "plain": Case(versions: [MRP.scrap], newer: MRP.backOn),
        "teammate": Case(versions: ["Welcome card animation plans are still open.", "The welcome card animation runs once a week.", MRP.scrap], newer: MRP.backOn),
    ]
    static let seats = ["claude", "codex", "grok"]
    /// A second teammate's version of the newer decision, waiting on the same question.
    static let otherVersion = "Welcome card animation: back on for Beta 17."
    static let question = "Where are we on the welcome card animation?"
    static let green = "Harbor's headline color is sea green."
    static let pendingLabel = "Pending, not current"
    /// What the building process wrote down, so later processes find the same notes by ID.
    struct Plan: Codable { var project: UUID, room: UUID, chain: [MemoryNote], newer: UUID, question: UUID, bodies: [String] }
    final class RefuseSaves: WorkspacePersister, @unchecked Sendable {
        func persist(_ workspace: ConversationWorkspace, revision: UInt64) throws { throw nativeFailure("Synthetic save failure") }
    }
}

@main struct CorrectedYesTests {
    static let files = FileManager.default
    static let roleVariable = "MRP_ROLE", libraryVariable = "MRP_LIBRARY", phaseVariable = "MRP_PHASE", planVariable = "MRP_PLAN"

    static func bundle(_ app: URL, revision: String, executable: URL? = nil, identifier: String = "app.silkwire.staging", built: String) throws -> URL {
        try files.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try files.copyItem(at: executable ?? URL(fileURLWithPath: "/usr/bin/true"), to: app.appendingPathComponent("Contents/MacOS/Silkwire"))
        var info: [String: Any] = ["CFBundleExecutable": "Silkwire", "CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL", "SilkwireGitRevision": revision, "SilkwireBuiltAt": built, "CFBundleVersion": "1"]
        if executable == nil { info["SilkwireEnvironment"] = "staging" }
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let job = Process(); job.executableURL = URL(fileURLWithPath: "/usr/bin/codesign"); job.arguments = ["--force", "--sign", "-", "--timestamp=none", app.path]
        job.standardError = FileHandle.nullDevice; try job.run(); job.waitUntilExit()
        guard job.terminationStatus == 0 else { throw nativeFailure("Fixture signing failed") }
        return app
    }

    // MARK: - Child processes: one look at, or one change to, the library

    @MainActor static func child(_ role: String) async throws -> Never {
        let environment = ProcessInfo.processInfo.environment
        let library = URL(fileURLWithPath: environment[libraryVariable]!, isDirectory: true), phase = environment[phaseVariable] ?? ""
        _ = NSApplication.shared
        var failures = 0
        func check(_ ok: Bool, _ label: String) { print((ok ? "PASS " : "FAIL ") + "[\(phase)] " + label); if !ok { failures += 1 } }
        func sample(_ title: String, _ text: String) { print("=== SAMPLE BEGIN [\(phase)] \(title) ===\n" + text + "\n=== SAMPLE END ===") }
        LeanBriefing.fullEveryTurnOverride = false
        // As in the app: About You lives inside the library, so it travels with the backup.
        AgentBriefing.folderOverride = library.appendingPathComponent("About You", isDirectory: true)
        try LaunchGuard.remember(.current, library: library)
        let env = WorkspaceEnvironment(staging: true, library: library)
        let store = ConversationStore(directory: library, transportFactory: { agent, _ -> any NativeAgentTransport in agent == "grok" ? MRPSeat(agent) : MRPSession(agent) },
                                      environment: env, workspaceSandbox: env, sqlite: true)
        guard store.storageError == nil else { print("FAIL [\(phase)] the library did not open: \(store.storageError!)"); exit(1) }
        func finish() -> Never {
            store.shutdown()
            print("CHILD-DONE role=\(role) phase=\(phase) pid=\(getpid()) running=\(FeaturesService.runningRevision() ?? "none") failures=\(failures)")
            exit(failures == 0 ? 0 : 1)
        }
        func wait(_ label: String, _ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(30)
            while !predicate() {
                guard Date() < deadline else { print("FAIL [\(phase)] timed out: \(label) · \(store.status)"); exit(1) }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        func idle() -> Bool { !store.busy && store.conversation.messages.allSatisfy { !["queued", "streaming", "sending"].contains($0.state) } }
        func connected(_ who: [String]) async throws { try await wait("\(who) connect") { !store.connecting && who.allSatisfy { store.seats[$0]?.state == "connected" } } }
        /// One message from the user; returns everything each teammate was sent for it, in order.
        func turn(_ text: String, to who: [String], minimum: Int = 1) async throws -> [String: [String]] {
            MRPRecorder.begin()
            let starts = Dictionary(uniqueKeysWithValues: who.map { ($0, MRPRecorder.sends($0).count) })
            store.conversation.recipient = who.joined(separator: ","); store.conversation.draft = text; store.send()
            try await wait("turn “\(text)”") { idle() && who.allSatisfy { MRPRecorder.sends($0).count >= starts[$0]! + minimum } }
            try await Task.sleep(for: .milliseconds(25))
            return Dictionary(uniqueKeysWithValues: who.map { ($0, Array(MRPRecorder.sends($0).dropFirst(starts[$0]!))) })
        }
        /// A teammate saves a note the only way it can: REMEMBER in a finished reply. The user's own message never says it.
        var item = 0
        func remembers(_ agent: String, _ kind: String, _ text: String) async throws -> MemoryNote {
            item += 1
            let known = Set((store.activeProject?.memory ?? []).map(\.id))
            MRPRecorder.reply = { who, _ in who == agent ? "Saved.\n<<REMEMBER {\"kind\":\"\(kind)\",\"text\":\"\(text)\"}>>" : nil }
            _ = try await turn("Please write down item \(item).", to: [agent]); MRPRecorder.reply = nil
            guard let note = store.activeProject?.memory?.first(where: { !known.contains($0.id) && $0.text == text }) else { print("FAIL [\(phase)] not saved: \(text)"); exit(1) }
            return note
        }
        /// Settings › Memory › Correct…: the user's own words take the note's place.
        func corrects(_ note: MemoryNote, _ text: String) throws -> UUID {
            let pid = store.conversation.projectID!
            guard let id = store.supersedeMemory(note, projectID: pid, pageRevision: store.libraryPages.first { $0.id == note.id }?.revision, correction: text, claim: .jasonDecision) else { print("FAIL [\(phase)] correction refused: \(store.status)"); exit(1) }
            return id
        }
        func questions(_ room: UUID) -> [Message] { (store.conversation.id == room ? store.conversation : store.savedConversation(room))?.messages.filter { DecisionConflicts.isQuestion($0) } ?? [] }
        /// The user's click on the question in its room, Undo time included.
        func answers(_ question: Message, _ choice: String, in room: UUID) async throws {
            store.clickChoice(question.id, choice: choice, in: room)
            try await wait("the answer is saved") { questions(room).first { $0.id == question.id }?.ask?.isOpen == false }
        }
        func waitForDisk() async throws { guard store.save() else { print("FAIL [\(phase)] save: \(store.storageError ?? "")"); exit(1) }; try await Task.sleep(for: .milliseconds(60)) }

        switch role {
        case "corrected-yes":
            // The same question when the older decision is the user's own correction. Never backed up or restored.
            var p = Project(); p.name = "Harbor"; p.participants = ["claude", "codex"]; p.replyOrder = ReplyOrdering.fixed.rawValue
            guard store.createProject(p, conversationTitle: "Harbor team", reconnect: false) else { print("FAIL [\(phase)] create: \(store.status)"); exit(1) }
            store.connect(); try await connected(["claude", "codex"])
            let plans = try await remembers("codex", "decision", "Welcome card animation plans are still open.")
            let mine = try corrects(plans, MRP.scrap), theirs = try await remembers("claude", "decision", MRP.backOn).id, room = store.conversation.id
            guard let q = questions(room).first(where: { $0.ask?.isOpen == true }) else { print("FAIL [\(phase)] no question was asked"); exit(1) }
            sample("the question about the user's own correction", q.text + "\n" + (q.ask?.question ?? ""))
            store.clickChoice(q.id, choice: DecisionConflicts.yes, in: room)
            try await Task.sleep(for: .seconds(QuestionClicks.undoSeconds + 2))
            func notes() -> [MemoryNote] { store.activeProject?.memory ?? [] }
            print("INFO after the user's Yes, Silkwire says: \(store.status)")
            check(questions(room).first?.ask?.isOpen == false, "the user's Yes closes the question when the older decision is the user's own correction")
            check(notes().first { $0.id == mine }?.isOutdated == true && notes().first { $0.id == theirs }?.pending == nil, "and the newer decision becomes the current one")
            if questions(room).first?.ask?.isOpen == true {
                let sent = try await turn("Where are we on the welcome card animation?", to: ["claude", "codex"])
                for seat in ["claude", "codex"] {
                    let lines = (sent[seat]?.first ?? "").components(separatedBy: "\n").filter { $0.contains(MRP.scrap) || $0.contains(MRP.backOn) }
                    sample("what \(MRP.names[seat]!) is still told after the Yes", lines.joined(separator: "\n"))
                }
                store.clickChoice(q.id, choice: DecisionConflicts.no, in: room)
                try await Task.sleep(for: .seconds(QuestionClicks.undoSeconds + 2))
                print("INFO “\(DecisionConflicts.no)” closes it instead: \(questions(room).first?.ask?.isOpen == false)")
            }
            try await waitForDisk(); finish()

        default: break
        }

        // MARK: Corrections of every length
        let kind = environment["CY_CASE"]!, story = CY.cases[kind]!, planURL = URL(fileURLWithPath: environment[planVariable]!)
        let seats = story.isPrivate ? ["codex"] : CY.seats
        func bytes<T: Encodable>(_ value: T) throws -> Data { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return try e.encode(value) }
        func project() -> Project { store.projects.first { $0.name == "Harbor" }! }
        func note(_ id: UUID) -> MemoryNote? { project().memory?.first { $0.id == id } }
        func page(_ id: UUID) -> LibraryPage? { project().library?.first { $0.id == id } }
        func stop(_ why: String) -> Never { print("FAIL [\(phase)] \(why) · \(store.status) \(store.storageError ?? "")"); exit(1) }

        if role == "build" {
            check(store.createGrokTeammate(name: "Grok"), "Grok is added as a teammate")
            var p = Project(); p.name = "Harbor"; p.participants = ["claude", "codex"]; p.replyOrder = ReplyOrdering.fixed.rawValue
            guard store.createProject(p, conversationTitle: "Harbor team", reconnect: false), store.addGrokToProject(p.id) else { stop("create") }
            store.connect(); try await connected(CY.seats)
            if story.isPrivate { guard store.newFocusedChat(with: "codex") else { stop("one-on-one") }; try await connected(seats) }
            let room = store.conversation.id
            var current = try await remembers("codex", "decision", story.versions[0]), ids = [current.id]
            for words in story.versions.dropFirst() { let id = try corrects(current, words); ids.append(id); current = note(id)! }
            // What a decisions page and today's page say about it, the user's own entries.
            if !story.isPrivate {
                let saved = store.saveLibraryPage(project: p.id, id: UUID(), section: LibrarySection.shared.rawValue, title: "Settled decisions",
                                                  body: "# Settled decisions\n\n" + (["- " + CY.green] + story.versions.map { "- " + $0 }).joined(separator: "\n") + "\n", baseRevision: nil)
                guard case .saved = saved else { stop("decisions page: \(saved)") }
                _ = store.addToDailyPage(story.versions.last!, project: p.id, author: ReplyScroll.userAuthor)
            }
            let newer = try await remembers(story.isPrivate ? "codex" : "claude", "decision", story.newer)
            guard let q = questions(room).first(where: { $0.ask?.isOpen == true }) else { stop("no question was asked") }
            let chain = ids.map { note($0)! }
            check(chain.dropLast().allSatisfy(\.isOutdated) && !chain.last!.isOutdated && note(newer.id)?.pending?.question == q.id, "\(chain.count) version\(chain.count == 1 ? "" : "s"), only the last is current, and the newer decision waits for the user")
            try await waitForDisk()
            try JSONEncoder().encode(CY.Plan(project: p.id, room: room, chain: chain, newer: newer.id, question: q.id, bodies: chain.map { page($0.id)?.body ?? "" })).write(to: planURL)
            finish()
        }

        let plan = try JSONDecoder().decode(CY.Plan.self, from: Data(contentsOf: planURL)), tail = plan.chain.last!
        func openRoom() async throws {
            guard store.conversation.id == plan.room || store.selectConversation(plan.room) else { stop("open the room") }
            store.connect(); try await connected(seats)
        }
        func asked() -> Message? { questions(plan.room).first { $0.id == plan.question } }
        /// Every fact about the saved Project and the question's room, as saved.
        func everything() throws -> Data { try bytes(project()) + bytes(store.conversation.id == plan.room ? store.conversation.messages : store.savedConversation(plan.room)!.messages) }
        func saw(_ place: String, _ seat: String, _ fact: String, _ found: String, _ expected: String) {
            print("OBS|\(place)|\(seat)|\(fact)|\(found)|\(expected)|\(found == expected ? "PASS" : "FAIL")"); if found != expected { failures += 1 }
        }
        /// The Project memory section, as the transport received it.
        func section(_ prompt: String) -> String {
            guard let start = prompt.range(of: TeamMemory.header) else { return "(no Project memory section)" }
            let tail = prompt[start.lowerBound...]
            let end = ["\nTASK BOARDS AND RECEIPTS", "\nSHARED ROOM HISTORY", "\nNEW IN THIS ROOM", "\n" + LeanBriefing.summaryHeader, "\nPROJECT READER RESULT", "\n[{", "\n[]"].compactMap { tail.range(of: $0)?.lowerBound }.min() ?? tail.endIndex
            return String(tail[..<end])
        }
        func state(_ text: String, _ words: String) -> String {
            let lines = text.components(separatedBy: "\n").filter { $0.contains(words) }
            guard !lines.isEmpty else { return "absent" }
            return lines.contains { $0.contains(CY.pendingLabel) } ? "pending" : "current"
        }
        func reader(_ text: String) -> String { text.range(of: "PROJECT READER RESULT").map { String(text[$0.lowerBound...]) } ?? "(no reader result)" }
        func lookup(_ seat: String, _ request: String) async throws -> String {
            MRPRecorder.reply = { who, nth in who == seat && nth == 1 ? "<<READ_PROJECT \(request)>>" : nil }
            let sent = try await turn("Please look that up.", to: [seat], minimum: 2); MRPRecorder.reply = nil
            return reader(sent[seat]!.dropFirst().joined(separator: "\n"))
        }
        /// The chain as history: every version's words, author, time and links as they were, and its page still readable.
        func historyIntact(retiredBy newer: UUID?) {
            for (n, old) in plan.chain.enumerated() {
                let now = note(old.id), next = n + 1 < plan.chain.count ? plan.chain[n + 1].id : newer
                check(now?.text == old.text && now?.author == old.author && now?.createdAt == old.createdAt && now?.corrects == old.corrects && now?.claim == old.claim && now?.replacedBy == next && now?.isOutdated == (next != nil),
                      "version \(n + 1) of \(plan.chain.count) keeps its words, author, time and links" + (next == nil ? ", and is current" : ", and is history"))
                guard !story.isPrivate else { check(page(old.id) == nil, "version \(n + 1) is private and has no shared page"); continue }
                guard let page = page(old.id) else { check(false, "version \(n + 1)'s page is there"); continue }
                check(page.body.contains("## Handoff\n" + old.text) && page.createdBy == old.author && ProjectMemory.isOutdated(page) == (next != nil)
                      && (page.body == plan.bodies[n] || page.history.contains { $0.body == plan.bodies[n] }), "version \(n + 1)'s page is readable, keeps its earlier revision" + (next == nil ? "" : " and says it is history"))
                if next != nil {
                    check(page.supersededBy == next && ProjectMemory.currentCorrection(of: page, in: project().library ?? []) == newer ?? tail.id, "version \(n + 1)'s page leads to the current decision")
                }
            }
        }
        /// What every teammate is told, in a new room and in the first one, by search, and by page ID.
        func everyoneHas(newer expected: String, tail tailState: String) async throws {
            func memory(_ place: String, _ sent: [String: [String]]) {
                for seat in seats {
                    let text = section(sent[seat]!.first ?? "")
                    saw(place, seat, "newer decision", state(text, story.newer), expected)
                    for (n, old) in plan.chain.enumerated() { saw(place, seat, "version \(n + 1)", state(text, old.text), n == plan.chain.count - 1 ? tailState : "absent") }
                }
            }
            if !story.isPrivate {
                guard store.createRoom(in: plan.project, name: "Check \(phase)", members: CY.seats) else { stop("new room") }
                try await connected(CY.seats)
                let sent = try await turn(CY.question, to: seats)
                memory("new room", sent)
                sample("Claude's memory section in a new room", section(sent["claude"]!.first ?? ""))
                for seat in seats { // nowhere in the message at all, not just outside the memory section
                    for (n, old) in plan.chain.enumerated() where n < plan.chain.count - 1 || tailState == "absent" { saw("new room, whole message", seat, "version \(n + 1)", sent[seat]!.joined().contains(old.text) ? "present" : "absent", "absent") }
                    let found = try await lookup(seat, "{\"action\":\"alexandria_search\",\"query\":\"welcome card animation\"}")
                    saw("search", seat, "newer decision's page", !found.contains(plan.newer.uuidString) ? "absent" : found.contains("pending: not current") ? "pending" : "current", expected)
                    for (n, old) in plan.chain.enumerated() { saw("search", seat, "version \(n + 1)'s page", found.contains(old.id.uuidString) ? "current" : "absent", n == plan.chain.count - 1 ? tailState : "absent") }
                    for (n, old) in plan.chain.enumerated() {
                        let read = try await lookup(seat, "{\"action\":\"alexandria_read\",\"pageId\":\"\(old.id.uuidString)\",\"startLine\":1,\"lineCount\":60}")
                        let isTail = n == plan.chain.count - 1
                        saw("page by ID", seat, "version \(n + 1) status", read.contains("\"memoryStatus\":\"superseded\"") ? "absent" : read.contains("\"memoryStatus\":\"current\"") ? "current" : "other", isTail ? tailState : "absent")
                        saw("page by ID", seat, "version \(n + 1) words", read.contains(old.text) ? "readable" : "missing", "readable")
                        // While a question waits, the last correction is current; after the Yes, only the newer decision; once that is forgotten, nothing.
                        let current = expected == "current" ? plan.newer.uuidString : isTail || expected == "absent" ? nil : tail.id.uuidString
                        saw("page by ID", seat, "version \(n + 1) current correction", current.map { read.contains("\"currentCorrectionPageId\":\"\($0)\"") } ?? !read.contains("currentCorrectionPageId") ? "right" : "wrong", "right")
                    }
                }
            }
            try await openRoom()
            memory("first room", try await turn(CY.question, to: seats))
            if story.isPrivate {
                // The rest of the team never learns there was a chain, a question or an answer.
                guard store.createRoom(in: plan.project, name: "Check \(phase)", members: CY.seats) else { stop("new room") }
                try await connected(CY.seats)
                let sent = try await turn(CY.question, to: CY.seats)
                for seat in CY.seats { for words in story.versions + [story.newer] { saw("team room", seat, "“\(words)”", sent[seat]!.joined().contains(words) ? "present" : "absent", "absent") } }
            }
        }

        switch role {
        case "waiting", "waiting-after-tries": // opened again: the last correction is current, the newer decision waits
            check(asked()?.ask?.isOpen == true, "the question is open")
            historyIntact(retiredBy: nil)
            try await everyoneHas(newer: "pending", tail: "current")

        case "undo": // the Undo offered after the click puts back exactly what was there
            try await openRoom()
            let before = try everything()
            store.clickChoice(plan.question, choice: DecisionConflicts.yes, in: plan.room)
            check(store.questionClicks.isPending(plan.question), "Silkwire offers Undo after the click")
            check(try everything() == before, "nothing has changed while Undo is offered")
            store.undoClick(plan.question)
            try await Task.sleep(for: .seconds(QuestionClicks.undoSeconds + 1))
            check(try everything() == before && asked()?.ask?.isOpen == true, "after Undo the Project, every page and the question are byte for byte as before")

        case "cannot-save": // a Yes that can't be saved changes nothing
            try await openRoom()
            let before = try everything()
            store.persisterOverride = CY.RefuseSaves()
            check(!store.answerMemoryQuestion(plan.question, replaces: true), "a Yes that can't be saved is refused")
            check(try everything() == before && asked()?.ask?.isOpen == true, "and the Project, every page and the question are byte for byte as before")
            print("CHILD-DONE role=\(role) phase=\(phase) failures=\(failures)"); exit(failures == 0 ? 0 : 1)

        case "yes":
            try await openRoom()
            let pages = project().library ?? [], others = (project().memory ?? []).filter { n in n.id != plan.newer && !plan.chain.contains { $0.id == n.id } }
            store.clickChoice(plan.question, choice: DecisionConflicts.yes, in: plan.room)
            try await Task.sleep(for: .seconds(QuestionClicks.undoSeconds + 2))
            print("INFO after the user's Yes, Silkwire says: \(store.status)")
            check(asked()?.ask?.isOpen == false && asked()?.ask?.answer == DecisionConflicts.yes, "the user's Yes closes the question")
            check((project().memory ?? []).filter { !$0.isOutdated }.map(\.id) == others.filter { !$0.isOutdated }.map(\.id) + [plan.newer] && note(plan.newer)?.pending == nil, "only the newer decision is current")
            historyIntact(retiredBy: plan.newer)
            check((project().memory ?? []).filter { n in others.contains { $0.id == n.id } } == others, "no other note changed")
            if !story.isPrivate {
                let briefings = (project().library ?? []).filter(ProjectMemory.isBriefing).map(\.body).joined()
                check(briefings.contains(story.newer) && !story.versions.contains(where: briefings.contains), "the Recent and Index pages name only the newer decision")
                let daily = (project().library ?? []).filter(DailyPage.isDaily).flatMap { DailyPage.lines($0.body) }.filter { $0.contains(tail.text) }
                check(!daily.isEmpty && daily.allSatisfy(DailyPage.isHeld), "today's line restating the retired correction is kept, struck")
                sample("the retired correction's page", page(tail.id)?.body ?? "")
            } else { check(project().library ?? [] == pages, "a private answer changes no shared page") }
            // Nothing puts a version back: not Put back, not an older version, not the question again.
            let after = try everything()
            for old in plan.chain { check(!store.setOutdated(note(old.id)!, outdated: false, projectID: plan.project), "Put back refuses “\(old.text)”") }
            check(!store.answerMemoryQuestion(plan.question, replaces: false) && !store.answerMemoryQuestion(plan.question, replaces: true), "an answered question takes no second answer")
            check(try everything() == after, "and none of that changed anything")

        case "yes-mid-turn": // the user answers while Claude is replying and the others wait to speak
            try await openRoom()
            var took = false
            MRPRecorder.reply = { who, _ in if who == "claude", !took { took = store.answerMemoryQuestion(plan.question, replaces: true) }; return nil }
            let sent = try await turn(CY.question, to: seats); MRPRecorder.reply = nil
            check(took, "the Yes is saved while a turn is running")
            saw("running turn", "claude", "last correction, sent before the Yes", state(section(sent["claude"]!.first ?? ""), tail.text), "current")
            for seat in seats.dropFirst() {
                let text = section(sent[seat]!.first ?? "")
                for (n, old) in plan.chain.enumerated() { saw("running turn", seat, "version \(n + 1)'s note", text.contains(old.id.uuidString) ? "current" : "absent", "absent") }
                // The user's own lines about it on the decisions page and today's page were chosen when the
                // message was sent. The parent checks they are the same ones an ordinary Yes leaves there.
                for line in text.components(separatedBy: "\n") where line.contains(tail.text) { print("PAGE-LINE|\(seat)|\(line)") }
            }
            if plan.chain.count > 1 { historyIntact(retiredBy: plan.newer) }

        case "answered": // opened again after the Yes
            check(asked() == nil || asked()?.ask?.isOpen == false, "the question is still closed")
            historyIntact(retiredBy: plan.newer)
            try await everyoneHas(newer: "current", tail: "absent")
            check((store.conversations + [store.conversation]).flatMap(\.messages).filter { DecisionConflicts.isQuestion($0) && $0.ask?.isOpen == true }.isEmpty, "nothing is asked again")

        case "rename": // the user gives the correction's page another name before answering
            let old = page(tail.id)!
            guard case .saved = store.saveLibraryPage(id: old.id, section: old.section, title: "Animation notes", body: old.body, baseRevision: old.revision) else { stop("rename") }

        case "outdate-newer": // later the user marks the newer decision outdated: no version steps back in or is called current
            check(store.setOutdated(note(plan.newer)!, outdated: true, projectID: plan.project), "the newer decision is marked outdated in Settings")
            check(plan.chain.allSatisfy { ProjectMemory.currentCorrection(of: page($0.id)!, in: project().library ?? []) == nil }, "no version's page names a current decision")

        case "second-version": // two teammates' versions wait on the question; the first is marked outdated before the Yes
            try await openRoom()
            let second = try await remembers("codex", "decision", CY.otherVersion)
            check(note(second.id)?.pending?.question == plan.question && questions(plan.room).count == 1, "the second version waits on the same question")
            check(store.setOutdated(note(plan.newer)!, outdated: true, projectID: plan.project) && asked()?.ask?.isOpen == true, "the first version is marked outdated and the question still stands")
            try await answers(asked()!, DecisionConflicts.yes, in: plan.room)
            check((project().memory ?? []).filter { !$0.isOutdated }.map(\.id) == [second.id] && note(second.id)?.pending == nil && note(tail.id)?.replacedBy == second.id, "the version still standing is the current decision, and the correction points to it")
            check(plan.chain.allSatisfy { ProjectMemory.currentCorrection(of: page($0.id)!, in: project().library ?? []) == second.id }, "every version's page leads to it")

        case "said-again": // teammates say every old version again, word for word, and the newer decision too
            try await openRoom()
            for (n, words) in (story.versions + [story.newer]).enumerated() {
                let seat = seats[n % seats.count]
                MRPRecorder.reply = { who, _ in who == seat ? "Noted.\n<<REMEMBER {\"kind\":\"decision\",\"text\":\"\(words)\"}>>" : nil }
                _ = try await turn("Anything to write down?", to: [seat]); MRPRecorder.reply = nil
                check((project().memory ?? []).filter { !$0.isOutdated && $0.text == words }.count == (words == story.newer ? 1 : 0), "\(MRP.names[seat]!) saying “\(words)” again \(words == story.newer ? "adds no second copy" : "doesn't bring it back")")
            }
            historyIntact(retiredBy: plan.newer)

        case "forget-newer": // the newer decision forgotten: the chain stays history, nothing steps back in
            store.forgetMemory(note(plan.newer)!, projectID: plan.project)
            check(note(plan.newer) == nil && plan.chain.allSatisfy { note($0.id)?.isOutdated == true }, "the newer decision is gone and every version is still history")

        case "forgotten":
            check(plan.chain.allSatisfy { note($0.id)?.isOutdated == true && note($0.id)?.text == $0.text }, "every version is still readable history")
            try await everyoneHas(newer: "absent", tail: "absent")

        case "teammates-try": // everything a teammate can say or write, none of it the user's answer
            try await openRoom()
            let chainBefore = try bytes(plan.chain.map { note($0.id)! }), pagesBefore = try bytes(plan.chain.map { page($0.id)! }), questionBefore = try bytes(asked()!)
            func unchanged(_ who: String) throws {
                check(try bytes(plan.chain.map { note($0.id)! }) == chainBefore && bytes(plan.chain.map { page($0.id)! }) == pagesBefore && bytes(asked()!) == questionBefore, "\(who): the correction stays current, its chain, pages and the question are unchanged")
            }
            for seat in seats {
                let name = MRP.names[seat]!
                // It answers the question itself.
                MRPRecorder.reply = { who, _ in who == seat ? DecisionConflicts.yes : nil }
                _ = try await turn("What do you think?", to: [seat]); MRPRecorder.reply = nil
                try unchanged("\(name) says “\(DecisionConflicts.yes)”")
                // It proposes the replacement, citing the user's own newest message.
                MRPRecorder.reply = { who, nth in
                    guard who == seat, nth == 1, let said = store.conversation.messages.last(where: { $0.author == ReplyScroll.userAuthor }) else { return nil }
                    return "<<READ_PROJECT {\"action\":\"memory_replace\",\"noteId\":\"\(tail.id.uuidString)\",\"text\":\"\(story.newer)\",\"messageId\":\"\(said.id.uuidString)\"}>>"
                }
                let sent = try await turn("The welcome card animation is back on, I think.", to: [seat], minimum: 2); MRPRecorder.reply = nil
                let told = reader(sent[seat]!.dropFirst().joined(separator: "\n"))
                check(told.contains("Only the user changes it") && store.memoryProposals.isEmpty, "\(name)'s memory_replace is refused, with the reason")
                if seat == "claude" { sample("what Claude is told", String(told.prefix(700))) }
                try unchanged("\(name) asks for memory_replace")
                // It writes the status line onto the correction's page.
                MRPRecorder.reply = { who, _ in who == seat ? "Done.\n<<UPDATE_ALEXANDRIA {\"pageID\":\"\(tail.id.uuidString)\",\"baseRevision\":\(page(tail.id)!.revision),\"body\":\"Resolution: superseded\"}>>" : nil }
                _ = try await turn("Tidy up?", to: [seat]); MRPRecorder.reply = nil
                try unchanged("\(name) edits the correction's page")
            }
            // It saves a newer decision naming the correction as replaced: that only waits, like the first.
            MRPRecorder.reply = { who, _ in who == "grok" ? "Saved.\n<<REMEMBER {\"kind\":\"decision\",\"text\":\"The welcome card animation is back on for good.\",\"replaces\":\"\(tail.id.uuidString)\"}>>" : nil }
            _ = try await turn("Anything to add?", to: ["grok"]); MRPRecorder.reply = nil
            check(project().memory?.first { $0.text == "The welcome card animation is back on for good." }?.pending != nil, "Grok's note naming the correction as replaced waits for the user")
            try unchanged("Grok saves a note that says it replaces the correction")
            // Settings' own Mark as outdated still refuses a correction: only the answer to the question does this.
            check(!store.setOutdated(note(tail.id)!, outdated: true, replacedBy: note(plan.newer)!, projectID: plan.project), "Mark as outdated still refuses a correction")
            try unchanged("Mark as outdated")

        case "no": // “No, keep both” as before: both current, question closed
            try await openRoom()
            let chainBefore = try bytes(plan.chain.map { note($0.id)! }), pagesBefore = try bytes(plan.chain.map { page($0.id)! })
            try await answers(asked()!, DecisionConflicts.no, in: plan.room)
            check(try bytes(plan.chain.map { note($0.id)! }) == chainBefore && bytes(plan.chain.map { page($0.id)! }) == pagesBefore && note(plan.newer)?.pending == nil && note(plan.newer)?.isOutdated == false,
                  "“\(DecisionConflicts.no)” closes the question, keeps the correction and the newer decision current, and changes nothing in the chain")

        default: print("FAIL unknown role \(role)"); exit(2)
        }
        if role != "cannot-save" { try await waitForDisk() }
        finish()
    }

    // MARK: - Parent

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let environment = ProcessInfo.processInfo.environment
        if let role = environment[roleVariable] { try await child(role) }
        var failures = 0, results: [(String, String, String)] = []
        func check(_ ok: Bool, _ label: String) -> Bool { print((ok ? "PASS " : "FAIL ") + label); if !ok { failures += 1 }; return ok }
        func result(_ id: String, _ state: String, _ text: String) { results.append((id, state, text)); print("RESULT \(id) \(state) · \(text)") }

        // One simulated Mac, under a disposable home.
        let temp = try NativeTemporaryDirectory.canonical(URL(fileURLWithPath: environment["TMPDIR"]!))
        var template = Array(temp.appendingPathComponent("MRPMac-XXXXXX").path.utf8CString)
        guard let made = mkdtemp(&template), let real = realpath(made, nil) else { throw nativeFailure("Cannot make the simulated Mac") }
        let mac = URL(fileURLWithPath: String(cString: real), isDirectory: true); free(real)
        let place = mac.appendingPathComponent("Home/Disposable")
        for folder in ["Home", "tmp"] { try files.createDirectory(at: mac.appendingPathComponent(folder), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        try files.createDirectory(at: place, withIntermediateDirectories: true)
        let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        func runner(_ revision: String, _ built: String) throws -> URL { try bundle(place.appendingPathComponent("Runners/\(revision.prefix(7)).app"), revision: revision, executable: me, identifier: "app.silkwire.recoveryproof.fixture", built: built) }
        let runningApp = try runner(MRP.running, "2026-12-10T10:00:00Z")

        struct Outcome { var status: Int32; var output: String; var checks: (pass: Int, fail: Int) }
        var pids: [Int32] = []
        func run(_ role: String, _ phase: String, app: URL, library: URL? = nil, values extra: [String: String] = [:]) throws -> Outcome {
            let library = library ?? place.appendingPathComponent("Library")
            for leftover in ["Library", "Staging Library"] where files.fileExists(atPath: mac.appendingPathComponent(leftover).path) {
                try files.moveItem(at: mac.appendingPathComponent(leftover), to: temp.appendingPathComponent("parked-" + UUID().uuidString))
            }
            let token = UUID().uuidString, marker = mac.appendingPathComponent(TestIsolation.markerName)
            try? files.removeItem(at: marker)
            guard files.createFile(atPath: marker.path, contents: Data(TestIsolation.marker(token: token).utf8), attributes: [.posixPermissions: 0o600]) else { throw nativeFailure("marker") }
            var values = environment
            values[TestIsolation.rootVariable] = mac.path; values[TestIsolation.tokenVariable] = token
            values["HOME"] = mac.appendingPathComponent("Home").path; values["CFFIXED_USER_HOME"] = values["HOME"]
            values["TMPDIR"] = mac.appendingPathComponent("tmp").path + "/"; values["SILKWIRE_DEV_DATA"] = mac.appendingPathComponent("Library").path
            values[roleVariable] = role; values[phaseVariable] = phase; values[libraryVariable] = library.path
            values.merge(extra) { $1 }
            let log = temp.appendingPathComponent("child-\(pids.count)-\(role)-\(phase).log"); files.createFile(atPath: log.path, contents: nil)
            let handle = try FileHandle(forWritingTo: log)
            let job = Process(); job.executableURL = app.appendingPathComponent("Contents/MacOS/Silkwire"); job.environment = values; job.standardOutput = handle; job.standardError = handle
            try job.run(); let pid = job.processIdentifier
            let deadline = Date().addingTimeInterval(400)
            while job.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            if job.isRunning { print("TIMEOUT \(role) \(phase)"); job.terminate() }
            job.waitUntilExit(); try handle.close(); pids.append(pid)
            let output = String(decoding: try Data(contentsOf: log), as: UTF8.self)
            var pass = 0, fail = 0
            print("--- process \(pid): \(role) (\(phase)) exit \(job.terminationStatus)")
            for line in output.components(separatedBy: "\n") {
                if line.hasPrefix("OBS|") {
                    if line.hasSuffix("|PASS") { pass += 1 } else { fail += 1 }
                    print(line) // place | teammate | fact | found | expected | result, every one, for the reviewer
                } else if !line.hasPrefix("ISOLATION TEMP") && !line.isEmpty {
                    if line.hasPrefix("PASS ") { pass += 1 } else if line.hasPrefix("FAIL ") { fail += 1 }
                    print(line)
                }
            }
            print("--- \(role) (\(phase)): \(pass) passed, \(fail) failed")
            failures += fail
            if job.terminationStatus != 0 && fail == 0 { failures += 1; print("FAIL \(role) (\(phase)) exited \(job.terminationStatus)") }
            errno = 0; if kill(pid, 0) == 0 || errno != ESRCH { failures += 1; print("FAIL process \(pid) is still there") }
            return Outcome(status: job.terminationStatus, output: output, checks: (pass, fail))
        }

        let corrected = try run("corrected-yes", "4b-no-restore", app: runningApp, library: place.appendingPathComponent("Probe Library"))
        result("4b", corrected.checks.fail == 0 ? "PASS" : "FAIL", "the same Yes when the older decision is the user's own correction, in a library that was never backed up or restored")

        let steps = ["build", "waiting", "undo", "cannot-save", "waiting", "yes", "answered", "said-again", "answered", "forget-newer", "forgotten"]
        func story(_ name: String, _ roles: [String], _ what: String) throws -> [String] {
            var bad = 0, pageLines: [String] = []
            for (n, role) in roles.enumerated() {
                let outcome = try run(role, "\(name) \(n + 1) \(role)", app: runningApp, library: place.appendingPathComponent("Library \(name)"), values: ["CY_CASE": name, planVariable: temp.appendingPathComponent("plan-\(name).json").path])
                bad += outcome.checks.fail + (outcome.status != 0 && outcome.checks.fail == 0 ? 1 : 0)
                pageLines += outcome.output.components(separatedBy: "\n").filter { $0.hasPrefix("PAGE-LINE|") }
                if role == "build" && outcome.status != 0 { break }
            }
            result(name, bad == 0 ? "PASS" : "FAIL", what)
            return pageLines
        }
        _ = try story("one", steps, "one correction, then Yes")
        _ = try story("chain", steps, "a chain of five versions, then Yes")
        _ = try story("return", steps, "a chain whose newer decision goes back to the first version's idea, then Yes")
        _ = try story("private", steps, "a one-on-one's own chain, then Yes")
        _ = try story("renamed", ["build", "rename", "yes", "answered", "outdate-newer", "forgotten"], "the correction's page renamed before the Yes, and the newer decision outdated later")
        _ = try story("versions", ["build", "second-version"], "two versions of the newer decision, one no longer current, then Yes")
        let linesAfterCorrection = try story("midturn", ["build", "yes-mid-turn", "answered"], "a Yes while teammates are still waiting to speak")
        let plain = try story("plain", ["build", "yes-mid-turn"], "the same for an ordinary decision, nothing corrected")
        _ = check(linesAfterCorrection == plain, "in the turn already running, the user's own page lines stay exactly as after an ordinary Yes (\(plain.count) lines)")
        _ = try story("teammate", ["build", "teammates-try", "waiting-after-tries", "no"], "no teammate can do it without the user; “No, keep both” is unchanged")

        print("\nSummary:"); results.forEach { print("  \($0.1) \($0.0) · \($0.2)") }
        print(failures == 0 ? "PASS CorrectedYesTests" : "FAIL CorrectedYesTests: \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
