import Foundation
import AppKit

// Questions polish (Jason, Dec 2): clickable answers inside the asker's message, the Undo, the
// answer chip beside a draft, typed answers, Dismiss, and Questions ↑ N's navigation rules.
// Pretend teammates only (a synthetic library in the suite's own root); nothing leaves the machine.
@MainActor final class PolishAskTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    var prompts: [String] = []
    var answer = "Plain reply"
    /// The next send fails at the provider (the question must stay open).
    var failNext = false
    /// The next send is refused before anything leaves (an input refusal): Silkwire knows it didn't send.
    var refuseNext = false
    /// The next send reaches the teammate, but its confirmation is lost (delivery unconfirmed).
    var dropConfirmationNext = false
    init(_ agent: String) { self.agent = agent }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: "fixture-polish-" + agent, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        if failNext { failNext = false; throw nativeFailure("Synthetic provider refusal") }
        if refuseNext { refuseNext = false; throw nativeInputRefusal("Synthetic refusal before sending") }
        prompts.append(text)
        if dropConfirmationNext { dropConfirmationNext = false; throw nativeFailure("Synthetic lost confirmation") }
        let words = answer
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(15))
            self?.eventHandler?(.delta(words))
            self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Stopped")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

/// Fix round 1: a computer driver that never touches anything. Its target is Messages, so a
/// click there is on the ask-first list (sending messages) and waits for Silkwire's own prompt.
@MainActor final class PolishSyntheticDriver: ComputerDriving {
    var backendName = "synthetic"
    var lastSyntheticEvent = Date.distantPast
    var performed: [String] = []
    func target(for request: ComputerRequest) -> ComputerTarget {
        ComputerTarget(appName: "Messages", bundleID: "com.apple.MobileSMS", windowTitle: "Messages", bundlePath: "/System/Applications/Messages.app")
    }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot {
        ComputerScreenshot(png: Data([0x89, 0x50, 0x4e, 0x47]), frame: CGRect(x: 0, y: 0, width: 4, height: 4), scale: 1, backend: "synthetic")
    }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] {
        performed.append(request.summary); return ["performed": request.summary]
    }
}

@main struct QuestionsPolishTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func wait(_ label: String, seconds: Double = 10, _ predicate: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < deadline else { print("TIMEOUT: " + label); return false }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return true
        }
        let open = "<<ASK_JASON "
        let marker = open + #"{"question":"Which wrapper for the guide?","choices":["Plain sleeve","Folded sheet","Ring binder"]}"# + ">>"

        // MARK: pure rules
        check(JasonAsks.answerLine("Folded sheet", number: 2) == "2. Folded sheet", "a click's line is the choice's number and words")
        let sample = JasonAsk(question: "Q", choices: ["Plain sleeve", "Folded sheet"])
        check(JasonAsks.choice(in: "2. Folded sheet", of: sample) == "Folded sheet" && JasonAsks.choice(in: "3. Folded sheet", of: sample) == nil, "a line names a choice only by its own number")
        let list = JasonAsks.extract(from: "Here are the options:\n\n1. Plain sleeve\n2. Folded sheet\n3. Ring binder")
        check(list.ask == nil && list.text.contains("2. Folded sheet"), "an ordinary numbered list is not a question: it stays text, with no links")
        check(JasonAsks.openCount([Message(author: "Eve", text: list.text, state: "completed")]) == 0, "a numbered list adds nothing to Questions")
        check(JasonAsks.howTo.contains("never approval"), "teammates are told a click is never approval for an ask-first action")
        check(JasonAsks.howTo.contains("2. short option") && JasonAsks.howTo.contains("Write an answer"), "teammates are told what a click and a typed answer look like")
        check(JasonAsks.howTo.contains("Their other messages close nothing"), "teammates are told ordinary messages close nothing (fix round 1)")

        var clicks = QuestionClicks()
        let askA = UUID(), roomA = UUID()
        let first = clicks.begin(ask: askA, room: roomA, author: "Eve", action: .answer(choice: "Folded sheet", number: 2))
        check(first?.line == "Sending to Eve…", "a click shows Sending to <asker>…")
        check(clicks.begin(ask: askA, room: roomA, author: "Eve", action: .dismiss) == nil, "during Undo the same question takes no second click (Dismiss included)")
        clicks.undo(askA)
        check(clicks.take(askA, serial: first!.serial) == nil, "an undone click never goes through")
        let second = clicks.begin(ask: askA, room: roomA, author: "Eve", action: .dismiss)
        check(second?.line == "Dismissing…" && clicks.take(askA, serial: first!.serial) == nil, "a later click never fires for an earlier serial")
        check(clicks.take(askA, serial: second!.serial)?.action == .dismiss && !clicks.isPending(askA), "the current click goes through once")
        check(QuestionClicks.Chip(ask: askA, room: roomA, author: "Eve", choice: "Folded sheet", number: 2).title == "Answer Eve: 2. Folded sheet", "the chip reads Answer <asker>: 2. Folded sheet")

        // MARK: Questions ↑ N (pure navigation, several questions above and below)
        func asking(_ author: String, _ q: String) -> Message { var m = Message(author: author, text: q, state: "completed"); m.ask = JasonAsk(question: q, choices: ["Yes", "No"]); return m }
        let q1 = asking("Eve", "One?"), q2 = asking("Codex", "Two?"), q3 = asking("Eve", "Three?")
        let plain = (0..<4).map { Message(author: "Claude", text: "Plain \($0)", state: "completed") }
        let room = [q1, plain[0], q2, plain[1], plain[2], q3, plain[3]]
        check(QuestionNavigator.next(from: plain[1].id, in: room) == q3.id, "from a row with questions above and below, the next one down comes first")
        check(QuestionNavigator.next(from: plain[3].id, in: room) == q1.id, "from the newest row it wraps to the oldest question")
        check(QuestionNavigator.arrow(from: plain[3].id, to: q1.id, in: room) == .up, "the arrow points up toward an older question")
        check(QuestionNavigator.arrow(from: plain[1].id, to: q3.id, in: room) == .down, "and down toward a newer one")
        var nav = QuestionNavigator()
        var visited: [UUID] = []
        for _ in 0..<4 { if let id = nav.jumpNext(reading: plain[3].id, in: room) { visited.append(id) } }
        check(visited == [q1.id, q2.id, q3.id, q1.id], "each click goes to the next open question, wrapping like Find Next")
        check(JasonAsks.openCount(room) == 3, "clicking never changes N")
        nav = QuestionNavigator(); nav.jumpNext(reading: plain[3].id, in: room)
        let after = QuestionNavigator.next(from: nav.origin(reading: plain[3].id), in: room)
        check(after == q2.id && QuestionNavigator.arrow(from: nav.target, to: after, in: room) == .down, "after a jump the arrow points toward the next question")
        var answered = room; answered[2].ask?.answer = "Yes"
        check(JasonAsks.openCount(answered) == 2 && QuestionNavigator.next(from: q1.id, in: answered) == q3.id, "answering lowers N and the next click skips it")
        var none = room; for i in none.indices where none[i].ask != nil { none[i].ask?.dismissed = true }
        check(JasonAsks.openCount(none) == 0 && QuestionNavigator.next(from: nil, in: none) == nil, "at zero there is nowhere to go (the button fades out)")
        check(QuestionNavigator.buttonLabel(open: 3, arrow: .up) == "Questions ↑ 3", "the button reads Questions ↑ N")

        // MARK: the room
        QuestionClicks.undoSeconds = 0.4
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("questions-polish-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let stage = WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging"))
        let library = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        var project = Project(); project.name = "Questions fixture"; project.participants = ["eve", "codex"]
        var conversation = Conversation(); conversation.projectID = project.id; conversation.recipient = "eve"
        try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project])).write(to: library.appendingPathComponent("workspace.json"))
        var made: [String: PolishAskTransport] = [:]
        // Silkwire's own approval prompt, synthetic: idle at once, the driver above, nothing real.
        let driver = PolishSyntheticDriver()
        let center = ComputerControlCenter(root: root.appendingPathComponent("Computer Control", isDirectory: true), driver: driver, live: false, initialIdle: 3600, systemIdle: { 3600 }, settings: ComputerAccessSettings())
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in let t = PolishAskTransport(agent); made[agent] = t; return t }, workspaceSandbox: stage, computer: center)
        defer { store.disconnect() }
        await store.start()
        guard await wait("connected", { !store.connecting && store.seats["eve"]?.state == "connected" && store.seats["codex"]?.state == "connected" }) else { print("QuestionsPolishTests: could not connect fixtures"); exit(1) }
        let eve = made["eve"]!, codex = made["codex"]!
        let roomID = store.conversation.id
        let eveName = names["eve"]!

        func ask(_ question: String? = nil) async -> Message? {
            eve.answer = "Two wrappers would work.\n\n" + (question ?? marker)
            store.conversation.recipient = "eve"
            store.conversation.draft = "How should we wrap the guide?"
            let heard = eve.prompts.count
            store.send()
            _ = await wait("Eve asked") { !store.busy && eve.prompts.count > heard && store.conversation.messages.last?.author == eveName && store.conversation.messages.last?.state == "completed" }
            eve.answer = "Thanks, noted."
            store.conversation.draft = ""
            return store.conversation.messages.last { $0.author == eveName }
        }
        func stored(_ id: UUID) -> JasonAsk? { store.conversation.messages.first { $0.id == id }?.ask }
        func jasonLines() -> [Message] { store.conversation.messages.filter { $0.author == ReplyScroll.userAuthor } }

        guard let asked = await ask(), asked.ask != nil else { print("FAIL: Eve's question was not captured"); exit(1) }
        check(asked.text == "Two wrappers would work." && asked.ask?.choices.count == 3, "the marker becomes the question under Eve's words")

        // Empty composer: Undo, then the answer line.
        let eveBefore = eve.prompts.count, codexBefore = codex.prompts.count, linesBefore = jasonLines().count
        store.clickChoice(asked.id, choice: "Folded sheet", in: roomID)
        check(store.questionClicks.pending[asked.id]?.line == "Sending to \(eveName)…", "an empty composer shows Sending to Eve… with Undo")
        store.clickChoice(asked.id, choice: "Ring binder", in: roomID)
        store.clickDismiss(asked.id, in: roomID)
        check(store.questionClicks.pending[asked.id]?.action == .answer(choice: "Folded sheet", number: 2), "a double click (or Dismiss) during Undo changes nothing")
        check(jasonLines().count == linesBefore && eve.prompts.count == eveBefore, "nothing is posted or sent while Undo shows")
        _ = await wait("answer delivered") { !store.busy && eve.prompts.count > eveBefore && stored(asked.id)?.isOpen == false }
        let line = jasonLines().last
        check(line?.text == "2. Folded sheet" && line?.answersAsk == asked.id && jasonLines().count == linesBefore + 1, "after Undo a room-visible line from Jason, 2. Folded sheet, tied to the question")
        check(eve.prompts.count == eveBefore + 1 && eve.prompts.last?.contains("2. Folded sheet") == true, "the asker gets it, once")
        check(codex.prompts.count == codexBefore, "only the asker gets a new turn")
        check(stored(asked.id)?.answer == "Folded sheet" && stored(asked.id)?.typed != true, "the question closes with the chosen answer once the send is accepted")
        check(store.questionClicks.pending.isEmpty, "the Undo is gone once the click went through")

        // Others see it in history on their next turn.
        store.conversation.recipient = "codex"
        store.conversation.draft = "Codex, anything to add?"
        let codexHeard = codex.prompts.count
        store.send()
        _ = await wait("codex replied") { !store.busy && codex.prompts.count > codexHeard }
        let heard = codex.prompts.last ?? ""
        check(heard.contains("Which wrapper for the guide?") && heard.contains("2. Folded sheet") && heard.contains("1. Plain sleeve"), "another teammate sees the question, its choices and Jason's 2. Folded sheet in history")
        check(!heard.contains(#""question":"Which wrapper"#), "no raw marker in what others read")

        // Undo: nothing is sent.
        store.reopenAsk(asked.id)
        let undoBefore = eve.prompts.count, undoLines = jasonLines().count
        store.clickChoice(asked.id, choice: "Plain sleeve", in: roomID)
        store.undoClick(asked.id)
        try await Task.sleep(for: .milliseconds(700))
        check(eve.prompts.count == undoBefore && jasonLines().count == undoLines && stored(asked.id)?.isOpen == true, "Undo sends nothing and the question stays open")
        check(store.questionClicks.pending[asked.id] == nil, "Undo clears the line, and the choices work again")

        // Dismiss uses the same Undo.
        store.clickDismiss(asked.id, in: roomID)
        check(store.questionClicks.pending[asked.id]?.line == "Dismissing…" && stored(asked.id)?.isOpen == true, "Dismiss waits out its Undo first")
        store.undoClick(asked.id)
        try await Task.sleep(for: .milliseconds(600))
        check(stored(asked.id)?.isOpen == true, "an undone Dismiss leaves the question open")
        store.clickDismiss(asked.id, in: roomID)
        _ = await wait("dismissed") { stored(asked.id)?.dismissed == true }
        check(stored(asked.id)?.dismissed == true && eve.prompts.count == undoBefore, "Dismiss closes the question after Undo and sends nothing")
        store.reopenAsk(asked.id)

        // Composer has words: the chip, Send and Cancel, the draft untouched.
        let picture = Attachment(name: "note.txt", mimeType: "text/plain", data: Data("draft attachment".utf8))
        store.conversation.recipient = "codex"
        store.conversation.draft = "Half-written thought for Codex"
        store.conversation.draftAttachments = [picture]
        let recipientsBefore = store.conversation.recipient, targetsBefore = store.targets
        store.clickChoice(asked.id, choice: "Ring binder", in: roomID)
        let chip = store.questionClicks.chip(for: roomID)
        check(chip?.title == "Answer \(eveName): 3. Ring binder" && store.questionClicks.pending.isEmpty, "with words in the composer a click offers the chip, never Undo")
        check(store.conversation.draft == "Half-written thought for Codex" && store.conversation.draftAttachments.map(\.id) == [picture.id], "the click never appends to the draft")
        store.cancelAnswerChip(room: roomID)
        check(store.questionClicks.chip(for: roomID) == nil && stored(asked.id)?.isOpen == true, "Cancel removes the chip and sends nothing")
        check(store.conversation.draft == "Half-written thought for Codex" && store.conversation.draftAttachments.map(\.id) == [picture.id] && store.conversation.recipient == recipientsBefore && store.targets == targetsBefore,
              "Cancel leaves text, attachments and recipients unchanged")
        store.clickChoice(asked.id, choice: "Ring binder", in: roomID)
        let chipEve = eve.prompts.count, chipCodex = codex.prompts.count
        store.sendAnswerChip(room: roomID)
        check(store.questionClicks.chip(for: roomID) != nil && store.answerRequest(for: asked.id) != nil, "the chip stays while its answer is on its way (fix round 1)")
        _ = await wait("chip answer delivered") { !store.busy && stored(asked.id)?.isOpen == false }
        check(store.questionClicks.chip(for: roomID) == nil, "the chip goes once the answer is delivered")
        check(stored(asked.id)?.answer == "Ring binder" && jasonLines().last?.text == "3. Ring binder", "the chip's Send answers the question")
        check(eve.prompts.count == chipEve + 1 && codex.prompts.count == chipCodex, "the chip's answer reaches only the asker")
        check(store.conversation.draft == "Half-written thought for Codex" && store.conversation.draftAttachments.map(\.id) == [picture.id] && store.conversation.recipient == recipientsBefore && store.targets == targetsBefore,
              "Send leaves text, attachments and recipients unchanged")
        store.reopenAsk(asked.id)

        // Fix round 2: Send again only after a confirmed failure ("didn't send").
        store.clickChoice(asked.id, choice: "Folded sheet", in: roomID)
        check(store.questionClicks.chip(for: roomID)?.outcome == nil, "a new chip has no failure note")
        eve.refuseNext = true
        let eveAtFirstTry = eve.prompts.count, chipFailLines = jasonLines().count
        store.sendAnswerChip(room: roomID)
        _ = await wait("chip send refused") { !store.busy && store.answerRequest(for: asked.id) == nil && jasonLines().count == chipFailLines + 1 && jasonLines().last?.state == "failed" }
        let failedChip = store.questionClicks.chip(for: roomID)
        check(stored(asked.id)?.isOpen == true, "chip path, didn't send: the question stays open")
        check(failedChip?.title == "Answer \(eveName): 2. Folded sheet" && failedChip?.outcome == .notSent && failedChip?.canResend == true && failedChip?.note(sending: false)?.contains("didn't send") == true,
              "chip path, didn't send: the chip stays with its note and offers Send again (outcome: \(String(describing: failedChip?.outcome)))")
        check(eve.prompts.count == eveAtFirstTry, "a send that didn't send reached nobody")
        check(store.conversation.draft == "Half-written thought for Codex" && store.conversation.draftAttachments.map(\.id) == [picture.id] && store.conversation.recipient == recipientsBefore && store.targets == targetsBefore,
              "chip path, didn't send: text, attachments and recipients unchanged")
        store.sendAnswerChip(room: roomID)
        _ = await wait("chip retry delivered") { !store.busy && stored(asked.id)?.isOpen == false }
        // Counted across BOTH attempts, from before the first one.
        check(stored(asked.id)?.answer == "Folded sheet" && eve.prompts.count == eveAtFirstTry + 1 && store.questionClicks.chip(for: roomID) == nil,
              "across both attempts Eve has exactly one copy (\(eve.prompts.count - eveAtFirstTry)), and the chip goes")
        check(store.conversation.draft == "Half-written thought for Codex" && store.conversation.draftAttachments.map(\.id) == [picture.id] && store.conversation.recipient == recipientsBefore && store.targets == targetsBefore,
              "and the draft is still untouched")
        store.reopenAsk(asked.id)

        // Fix round 2: Eve receives the answer but the confirmation is lost. She has exactly one
        // copy; the chip keeps the answer and its note; nothing offers or sends it again.
        store.clickChoice(asked.id, choice: "Plain sleeve", in: roomID)
        eve.dropConfirmationNext = true
        let eveAtDrop = eve.prompts.count, dropLines = jasonLines().count
        store.sendAnswerChip(room: roomID)
        _ = await wait("confirmation dropped") { !store.busy && store.answerRequest(for: asked.id) == nil && jasonLines().count == dropLines + 1 && jasonLines().last?.state == "unconfirmed" }
        let unsure = store.questionClicks.chip(for: roomID)
        check(eve.prompts.count == eveAtDrop + 1 && eve.prompts.last?.contains("1. Plain sleeve") == true, "Eve received the answer once")
        check(unsure?.title == "Answer \(eveName): 1. Plain sleeve" && unsure?.outcome == .unconfirmed && unsure?.canResend == false && unsure?.note(sending: false)?.contains("unconfirmed") == true,
              "delivery unconfirmed: the chip keeps the answer visible with its note, and no resend is offered")
        store.sendAnswerChip(room: roomID)
        try await Task.sleep(for: .milliseconds(600))
        check(eve.prompts.count == eveAtDrop + 1 && jasonLines().count == dropLines + 1 && store.answerRequest(for: asked.id) == nil, "the chip's Send does nothing now: Eve still has exactly one copy")
        check(store.conversation.draft == "Half-written thought for Codex" && store.conversation.draftAttachments.map(\.id) == [picture.id] && store.conversation.recipient == recipientsBefore,
              "delivery unconfirmed: the draft is untouched")
        store.cancelAnswerChip(room: roomID)
        store.conversation.draft = ""; store.conversation.draftAttachments = []
        store.reopenAsk(asked.id)

        // A failed send: the question stays open.
        eve.failNext = true
        let failLines = jasonLines().count
        store.clickChoice(asked.id, choice: "Plain sleeve", in: roomID)
        _ = await wait("failed send settled") { !store.busy && jasonLines().count == failLines + 1 && ["failed", "unconfirmed"].contains(jasonLines().last?.state ?? "") }
        check(["failed", "unconfirmed"].contains(jasonLines().last?.state ?? "") && stored(asked.id)?.isOpen == true, "a send that fails leaves the question open")
        check(store.answerRequest(for: asked.id) == nil && store.questionClicks.pending.isEmpty, "and its choices can be clicked again")

        // Fix round 1: ordinary words close nothing; only Write an answer on a question closes it.
        store.conversation.recipient = "codex"
        store.conversation.draft = "Telling Codex something else"
        let toCodex = codex.prompts.count
        store.send()
        _ = await wait("codex heard") { !store.busy && codex.prompts.count > toCodex }
        check(stored(asked.id)?.isOpen == true, "words sent only to someone else leave the question open")
        // A second open question from the same teammate.
        let secondMarker = open + #"{"question":"Should the cover show the shop's hours?","choices":["Yes","No"]}"# + ">>"
        guard let other = await ask(secondMarker), other.ask?.question == "Should the cover show the shop's hours?" else { print("FAIL: Eve's second question was not captured"); exit(1) }
        check(stored(asked.id)?.isOpen == true && stored(other.id)?.isOpen == true, "two open questions from Eve")
        for words in ["Thanks", "New topic: can you check the rota for Saturday?"] {
            store.conversation.recipient = "eve"
            store.conversation.draft = words
            let heardBefore = eve.prompts.count
            store.send()
            _ = await wait("eve replied to \(words)") { !store.busy && eve.prompts.count > heardBefore && store.conversation.messages.last?.author == eveName && store.conversation.messages.last?.state == "completed" }
            check(stored(asked.id)?.isOpen == true && stored(other.id)?.isOpen == true && jasonLines().last?.answersAsk == nil, "\"\(words)\" to Eve closes nothing: both questions stay open")
        }
        // Write an answer on the first question: tied to it; only it closes.
        store.answerAskInOwnWords(asked.id, in: roomID)
        let opening = JasonAsks.opening(author: eveName, question: "Which wrapper for the guide?")
        check(store.conversation.draft.hasPrefix(opening), "Write an answer starts the draft with the question's opening")
        store.conversation.draft += "A folded sheet with a pocket"
        let typedEve = eve.prompts.count
        store.send()
        _ = await wait("eve got the written answer") { !store.busy && eve.prompts.count > typedEve && stored(asked.id)?.isOpen == false }
        check(stored(asked.id)?.answer == "A folded sheet with a pocket" && stored(asked.id)?.typed == true, "the written answer closes that question, shown as Jason's own words")
        check(jasonLines().last?.answersAsk == asked.id, "a written answer is tied to its question")
        check(stored(other.id)?.isOpen == true, "Eve's other open question stays open")
        check(eve.prompts.last?.contains(opening + "A folded sheet with a pocket") == true, "Eve receives it with the question's opening")

        // An answer is not approval: a harmless simulated ask-first action (a synthetic click into
        // Messages) waits for Silkwire's own prompt; clicking Yes on Eve's question posts the
        // answer in chat and leaves that prompt waiting.
        check(store.computer === center, "the room uses the synthetic computer center")
        let roomKey = roomID.uuidString.lowercased()
        let action = try ComputerRequest.parse("<<COMPUTER " + #"{"action":"click","x":40,"y":40,"reason":"send the summary"}"# + ">>")!
        let actionTask = Task { @MainActor in await center.perform(action, agent: "eve", conversationID: roomKey, requestID: "simulated-ask-first", projectRoots: [], progress: { _ in }) }
        _ = await wait("ask-first prompt") { !center.pending.isEmpty }
        let approval = center.pending.first
        check(approval != nil && driver.performed.isEmpty, "the simulated action waits for Silkwire's approval prompt (rule: \(approval?.ruleTitle ?? "none"))")
        let yesEve = eve.prompts.count, yesLines = jasonLines().count
        store.clickChoice(other.id, choice: "Yes", in: roomID)
        _ = await wait("Yes delivered") { !store.busy && eve.prompts.count > yesEve && stored(other.id)?.isOpen == false }
        check(jasonLines().count == yesLines + 1 && jasonLines().last?.text == "1. Yes" && jasonLines().last?.answersAsk == other.id, "clicking Yes posts 1. Yes in the chat, tied to the question")
        try await Task.sleep(for: .milliseconds(300))
        check(center.pending.map(\.id) == [approval?.id].compactMap { $0 } && driver.performed.isEmpty, "the action still waits for Silkwire's own approval prompt; nothing ran")
        if let id = approval?.id { center.resolve(id, allow: false) }
        let outcome = await actionTask.value
        check(outcome.result["denied"] as? Bool == true && driver.performed.isEmpty, "only the prompt decides it (here: Don't allow), and nothing ran")

        // Ask-first actions are never approved by a click: the click carries the line only.
        // Every message tied to a question is that question's choice line or a written answer to it.
        check(jasonLines().filter { $0.answersAsk != nil }.allSatisfy { line in
            guard let target = store.conversation.messages.first(where: { $0.id == line.answersAsk }), let question = target.ask else { return false }
            return JasonAsks.choice(in: line.text, of: question) != nil || line.text.hasPrefix(JasonAsks.opening(author: target.author, question: question.question))
        }, "a click's message is the choice line and nothing else; a written answer carries its question's opening")

        print("QuestionsPolishTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
