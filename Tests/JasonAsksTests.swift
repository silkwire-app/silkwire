import Foundation
import AppKit
import SwiftUI

// Questions for Jason: the marker, the stripe's state, the room's count and what a click
// actually sends. Pretend teammates only; nothing leaves the machine.
@MainActor final class AskTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    var prompts: [String] = []
    var answer = "Plain reply"
    /// Keeps a reply running until stopped, so a test can outlast the Esc hint.
    var hold = false
    init(_ agent: String) { self.agent = agent }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: "fixture-" + agent, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        guard !hold else { return }
        let words = answer
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(15))
            self?.eventHandler?(.delta(words))
            self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Stopped by Jason")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

@main struct JasonAsksTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0
        func check(_ value: Bool, _ label: String) throws {
            guard value else { throw nativeFailure("FAIL: " + label) }
            checks += 1; print("PASS " + label)
        }
        func wait(_ label: String, _ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(10)
            while !predicate() {
                guard Date() < deadline else { throw nativeFailure("Timed out: " + label) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let open = "<<ASK_JASON "
        let good = open + #"{"question":"Ship it?","choices":["Yes","Not yet"]}"# + ">>"

        // The marker.
        let basic = JasonAsks.extract(from: "Here is my view.\n\n" + good)
        try check(basic.text == "Here is my view.", "the marker leaves the reply text")
        try check(basic.ask == JasonAsk(question: "Ship it?", choices: ["Yes", "Not yet"]), "the question and choices are read")
        try check(JasonAsks.extract(from: "No question here << at all").ask == nil, "an ordinary reply has no question")
        let tricky = JasonAsks.extract(from: open + #"{"question":"Is } or >> fine, \"really\"?","choices":[]}"# + ">>")
        try check(tricky.ask?.question == #"Is } or >> fine, "really"?"#, "braces, quotes and >> inside the question are safe")
        try check(JasonAsks.extract(from: open + #"{"question":"Open question"}"# + ">>").ask?.choices == [], "choices are optional")
        let two = JasonAsks.extract(from: good + "\n" + open + #"{"question":"Second?"}"# + ">>")
        try check(two.ask?.question == "Ship it?" && two.text.isEmpty, "only the first question counts and neither shows as text")
        let many = open + #"{"question":"Pick","choices":["a","b","c","d","e"]}"# + ">>"
        try check(JasonAsks.extract(from: many).ask == nil && JasonAsks.extract(from: many).text == many, "an invalid question stays visible instead of vanishing")
        let long = open + "{\"question\":\"" + String(repeating: "x", count: 301) + "\"}>>"
        try check(JasonAsks.extract(from: long).ask == nil, "an overlong question is refused")
        try check(JasonAsks.extract(from: open + #"{"question":"  "}"# + ">>").ask == nil, "a blank question is refused")
        let same = open + #"{"question":"Pick","choices":["Yes","yes"]}"# + ">>"
        try check(JasonAsks.extract(from: same).ask?.choices == ["Yes"], "repeated choices collapse")

        // While it streams.
        try check(JasonAsks.visibleText("Thinking <<ASK", streaming: true) == "Thinking ", "a marker just opening never flashes")
        try check(JasonAsks.visibleText("Thinking " + open + #"{"question":"Sh"#, streaming: true) == "Thinking", "a half-written question stays hidden")
        try check(JasonAsks.visibleText("a << b", streaming: true) == "a << b", "ordinary text is left alone")
        var streaming = Message(author: "Claude", text: "Hello " + good, state: "completed")
        try check(streaming.forDisplay.text == "Hello", "an uncaptured marker is never displayed")
        streaming.state = "streaming"
        try check(streaming.forDisplay.text == "Hello", "nor while streaming")

        // State and old libraries.
        var message = Message(author: "Claude", text: "x", state: "completed")
        try check(JasonAsks.openCount([message]) == 0, "a message without a question does not count")
        message.ask = JasonAsk(question: "Q", choices: [])
        let other = Message(author: "Eve", text: "y", state: "completed")
        try check(JasonAsks.openCount([other, message]) == 1 && JasonAsks.firstOpen([other, message]) == message.id, "an open question counts and can be found")
        var done = message; done.ask?.answer = "Yes"
        var skipped = message; skipped.ask?.dismissed = true
        try check(JasonAsks.openCount([done, skipped]) == 0, "answered and dismissed questions stop counting")
        let round = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(done))
        try check(round.ask == done.ask, "a question survives saving")
        let older = try JSONDecoder().decode(Message.self, from: Data(#"{"id":"11111111-1111-1111-1111-111111111111","author":"Eve","text":"Old","state":"completed"}"#.utf8))
        try check(older.ask == nil, "older saved messages still load")

        // The room.
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("silkwire-asks-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let stage = WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging"))
        let library = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        var project = Project(); project.name = "Ask fixture"; project.participants = ["eve", "codex"]
        var conversation = Conversation(); conversation.projectID = project.id; conversation.recipient = "eve"
        try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project])).write(to: library.appendingPathComponent("workspace.json"))
        var made: [String: AskTransport] = [:]
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in let t = AskTransport(agent); made[agent] = t; return t }, workspaceSandbox: stage)
        defer { store.disconnect() }
        await store.start()
        try await wait("connected") { !store.connecting && store.seats["eve"]?.state == "connected" && store.seats["codex"]?.state == "connected" }
        let eve = made["eve"]!, codex = made["codex"]!

        func ask() async throws -> Message {
            eve.answer = "My recommendation is yes.\n\n" + good
            store.conversation.recipient = "eve"
            store.conversation.draft = "What do you think?"
            store.send()
            try await wait("Eve replied") { !store.busy && store.conversation.messages.last { $0.author == names["eve"] }?.state == "completed" }
            eve.answer = "Thanks, on it."
            return store.conversation.messages.last { $0.author == names["eve"] }!
        }
        let asked = try await ask()
        try check(eve.prompts.first?.contains("ASK_JASON") == true, "teammates are told how to ask")
        try check(eve.prompts.first?.contains("never approval") == true, "teammates are told a click is not approval")
        try check(asked.text == "My recommendation is yes.", "the question leaves the transcript text")
        try check(asked.ask?.question == "Ship it?" && store.openAskCount == 1 && store.firstOpenAskID == asked.id, "the room counts it")

        // A click goes to the teammate who asked, as an ordinary message.
        let codexBefore = codex.prompts.count, eveBefore = eve.prompts.count
        store.answerAsk(asked.id, with: "Made up choice")
        try check(store.openAskCount == 1 && eve.prompts.count == eveBefore, "only an offered choice can be sent")
        store.answerAsk(asked.id, with: "Not yet")
        try check(store.openAskCount == 1, "a click does not close the question before it is sent")
        store.answerAsk(asked.id, with: "Not yet")
        // Questions polish: a click posts the choice's number and words.
        let line = "2. Not yet"
        try await wait("answer delivered") { !store.busy && eve.prompts.count >= eveBefore + 1 }
        try check(store.openAskCount == 0, "the question closes once the answer is sent")
        try check(eve.prompts.count == eveBefore + 1, "a double click sends once")
        try check(store.conversation.messages.first { $0.id == asked.id }?.ask?.answer == "Not yet", "the answer is recorded on the question")
        try check(eve.prompts.last?.contains(line) == true, "the teammate gets the question with the answer")
        try check(codex.prompts.count == codexBefore, "nobody else is spent on it")
        try check(store.conversation.messages.contains { $0.author == "Jason" && $0.text == line }, "the answer is an ordinary message from Jason")
        store.answerAsk(asked.id, with: "Yes")
        try await Task.sleep(for: .milliseconds(100))
        try check(eve.prompts.count == eveBefore + 1, "a second click sends nothing")
        store.reopenAsk(asked.id)
        try check(store.openAskCount == 1 && store.conversation.messages.first { $0.id == asked.id }?.ask?.answer == nil, "Reopen brings it back")

        // Something else, and Dismiss.
        let opening = JasonAsks.opening(author: names["eve"]!, question: "Ship it?")
        store.conversation.draft = ""
        store.answerAskInOwnWords(asked.id)
        try check(store.conversation.draft == opening && store.openAskCount == 1, "Something else starts an answer and leaves the question open")
        store.answerAskInOwnWords(asked.id)
        try check(store.conversation.draft == opening, "a second click does not repeat the opening")
        store.conversation.draft = ""
        try check(store.openAskCount == 1, "abandoning that draft leaves the question open")
        store.conversation.draft = "Half-written thought"
        store.answerAskInOwnWords(asked.id)
        try check(store.conversation.draft == opening + "Half-written thought" && store.openAskCount == 1, "words already in the composer are kept")
        let ownBefore = eve.prompts.count
        store.conversation.recipient = "eve"
        store.conversation.draft = opening + "Ship it Friday"
        store.send()
        try await wait("own answer delivered") { !store.busy && eve.prompts.count > ownBefore }
        try check(store.openAskCount == 0 && store.conversation.messages.first { $0.id == asked.id }?.ask?.answer == "Ship it Friday", "sending your own words closes it with those words")
        store.reopenAsk(asked.id)
        store.conversation.draft = opening
        try check(store.openAskCount == 1, "Reopen works after your own words too")
        store.conversation.draft = ""
        store.dismissAsk(asked.id)
        try check(store.openAskCount == 0 && store.conversation.messages.first { $0.id == asked.id }?.ask?.dismissed == true, "Dismiss clears the count")
        store.reopenAsk(asked.id)

        // A disconnected teammate cannot silently lose the answer.
        let reasked = store.conversation.messages.first { $0.id == asked.id }!
        let saved = store.seats["eve"]
        store.seats["eve"]?.state = "disconnected"
        store.answerAsk(reasked.id, with: "Yes")
        try check(store.openAskCount == 1 && store.status.contains("isn't connected"), "answering a disconnected teammate says so and keeps the question open")
        store.seats["eve"] = saved

        // The same question asked twice: Jason's click closes the one he clicked.
        let newer = try await ask()
        // Questions polish fix round 1: asking again sent Eve ordinary words, which close nothing.
        try check(store.conversation.messages.first { $0.id == asked.id }?.ask?.isOpen == true, "ordinary words to the asker leave its earlier question open")
        try check(newer.id != asked.id && store.openAskCount == 2, "a repeated question counts on its own")
        store.answerAsk(asked.id, with: "Yes")
        try await wait("older answered") { !store.busy && store.openAskCount == 1 }
        try check(store.conversation.messages.first { $0.id == asked.id }?.ask?.answer == "Yes", "clicking the older question closes the older one")
        try check(store.conversation.messages.first { $0.id == newer.id }?.ask?.isOpen == true, "the newer one stays open")
        store.reopenAsk(asked.id)
        store.conversation.recipient = "eve"
        store.conversation.draft = ""
        store.answerAskInOwnWords(asked.id)
        store.conversation.draft += "In my own words"
        store.send()
        try await wait("older answered in own words") { !store.busy && store.openAskCount == 1 }
        try check(store.conversation.messages.first { $0.id == asked.id }?.ask?.answer == "In my own words" && store.conversation.messages.first { $0.id == newer.id }?.ask?.isOpen == true, "Something else on the older question closes the older one")

        // Jason dismisses a question while his answer to it is on the way: its twin stays open.
        func delivered(_ sending: () -> Void) async throws {
            let before = store.conversation.messages.filter { $0.author == "Jason" }.count
            sending()
            try await wait("delivered") {
                let sent = store.conversation.messages.filter { $0.author == "Jason" }
                return !store.busy && sent.count == before + 1 && sent.last?.state == "sent"
            }
        }
        func stored(_ id: UUID) -> JasonAsk? { store.conversation.messages.first { $0.id == id }?.ask }
        store.reopenAsk(asked.id)
        try await delivered { store.answerAsk(asked.id, with: "Yes"); store.dismissAsk(asked.id) }
        try check(stored(asked.id)?.dismissed == true && stored(asked.id)?.answer == nil, "a question dismissed mid-send stays dismissed")
        try check(stored(newer.id)?.isOpen == true && stored(newer.id)?.answer == nil, "a clicked answer never lands on a repeated question")
        store.reopenAsk(asked.id)
        store.conversation.draft = ""
        store.answerAskInOwnWords(asked.id)
        store.dismissAsk(asked.id)
        store.conversation.draft += "Changed my mind"
        try await delivered { store.send() }
        try check(stored(newer.id)?.isOpen == true && stored(newer.id)?.answer == nil, "Something else never lands on a repeated question")
        // That Something else is finished, so a later answer typed by hand still closes the open one.
        let typed = JasonAsks.opening(author: store.conversation.messages.first { $0.id == newer.id }!.author, question: "Ship it?") + "Typed by hand"
        store.conversation.draft = typed
        try await delivered { store.send() }
        try check(stored(newer.id)?.answer == "Typed by hand", "Something else leaves nothing behind for the next send")
        store.reopenAsk(newer.id)
        // Something else pressed on a second question while the first answer is on its way.
        store.reopenAsk(asked.id)
        store.conversation.draft = ""
        store.answerAskInOwnWords(asked.id)
        store.conversation.draft += "First answer"
        try await delivered { store.send(); store.answerAskInOwnWords(newer.id) }
        try check(stored(asked.id)?.answer == "First answer" && stored(newer.id)?.isOpen == true, "an answer on its way keeps the question it was sent for")
        try check(store.conversation.draft == String(typed.dropLast("Typed by hand".count)), "the second Something else keeps its composer")
        store.conversation.draft = ""

        try await wait("saved") {
            let data = try? Data(contentsOf: library.appendingPathComponent("workspace.json"))
            let workspace = data.flatMap { try? JSONDecoder().decode(ConversationWorkspace.self, from: $0) }
            return workspace?.conversations.flatMap(\.messages).contains { $0.ask?.question == "Ship it?" } == true
        }
        try check(true, "the question is on disk")

        // A send that fails never closes the question.
        let writer = store.persistenceWriter
        store.persistenceWriter = { _, _ in throw nativeFailure("Synthetic disk failure") }
        let failedBefore = eve.prompts.count
        store.answerAsk(newer.id, with: "Not yet")
        try await wait("failed send settled") { store.conversation.messages.contains { $0.author == "Jason" && $0.state == "failed" && $0.text == "2. Not yet" } }
        try check(store.openAskCount == 1 && eve.prompts.count == failedBefore, "a failed send keeps the question open and reaches nobody")
        // A Something else answer that failed returns to the composer still tied to its question.
        store.reopenAsk(asked.id)
        store.conversation.draft = ""
        store.answerAskInOwnWords(asked.id)
        store.conversation.draft += "Retry me"
        store.send()
        try await wait("failed Something else restored") { !store.busy && store.conversation.draft.hasSuffix("Retry me") }
        try check(stored(asked.id)?.isOpen == true && stored(newer.id)?.isOpen == true, "a failed Something else closes nothing")
        store.persistenceWriter = writer
        store.storageError = nil
        try await delivered { store.send() }
        try check(stored(asked.id)?.answer == "Retry me" && stored(newer.id)?.isOpen == true, "the retry closes the question it began on")
        // A picture of the stripe, for a person to look at.
        if let folder = ProcessInfo.processInfo.environment["ASK_RENDER_DIR"] {
            let sample = JasonAsk(question: "Should read first be on by default for everyone?", choices: ["Yes, on for everyone", "Only for new rooms", "Leave it off"])
            let none = JasonAskChoices.Actions(choose: { _ in }, dismiss: {}, undo: {}, reopen: {})
            var answered = sample; answered.answer = "Only for new rooms"
            let picture = VStack(alignment: .leading, spacing: 18) {
                JasonAskChoices(ask: sample, author: "Claude", actions: none)
                JasonAskChoices(ask: answered, author: "Claude", actions: none)
            }.padding(20).frame(width: 760).background(Color(red: 0.11, green: 0.11, blue: 0.13)).environment(\.colorScheme, .dark)
            let renderer = ImageRenderer(content: picture); renderer.scale = 2
            let image = try renderer.nsImage.flatMap { $0.tiffRepresentation }.flatMap { NSBitmapImageRep(data: $0) }?.representation(using: .png, properties: [:]) ?? { throw nativeFailure("No picture") }()
            try image.write(to: URL(fileURLWithPath: folder).appendingPathComponent("ask-stripe.png"))
        }
        // Something else targets the asker for this message, independent of chips.
        let eveOpening = JasonAsks.opening(author: names["eve"]!, question: "Ship it?")
        store.conversation.recipient = "codex"
        store.conversation.draft = ""
        store.answerAskInOwnWords(newer.id)
        try check(store.conversation.recipient == "codex", "Something else preserves the selection without adding the teammate who asked")
        store.conversation.recipient = "codex"
        store.conversation.draft += "Told Codex instead"
        let codexHeard = codex.prompts.count, eveHeard = eve.prompts.count
        try await delivered { store.send() }
        try check(eve.prompts.count == eveHeard + 1 && codex.prompts.count == codexHeard && store.conversation.recipient == "codex", "Something else reaches only the asker and keeps Codex selected")
        try check(stored(newer.id)?.answer == "Told Codex instead", "Something else settles its exact question despite the chips")
        store.reopenAsk(newer.id)
        store.conversation.draft = eveOpening + "Typed to Codex"
        try await delivered { store.send() }
        try check(stored(newer.id)?.isOpen == true, "a typed answer sent to someone else leaves the question open")
        store.conversation.recipient = "eve,codex"
        store.conversation.draft = eveOpening + "Everyone hears this"
        try await delivered { store.send() }
        try check(stored(newer.id)?.answer == "Everyone hears this", "an answer that includes the teammate who asked closes it")
        store.reopenAsk(newer.id)
        store.conversation.recipient = "eve"

        // Esc asks first: one stray press stops nothing, a second press stops.
        store.conversation.draft = "Long job"
        store.send()
        try check(store.busy && !store.stopArmed, "sending does not arm Stop")
        store.escapePressed()
        try check(store.stopArmed && !store.stopping, "the first Esc only asks")
        store.escapePressed(isRepeat: true)
        try check(store.stopArmed && !store.stopping, "holding Esc down is not a second press")
        store.escapePressed()
        try check(store.stopping && !store.stopArmed, "the second Esc stops")
        try await wait("stopped") { !store.busy && !store.stopping }
        // The reply stays running through the timeout, so only the timer can clear the hint.
        store.conversation.draft = "Another job"
        ConversationStore.escapeWindow = 0.05
        eve.hold = true
        let heardBefore = eve.prompts.count
        store.send()
        try await wait("reply running") { eve.prompts.count == heardBefore + 1 }
        store.escapePressed()
        try check(store.stopArmed, "the first Esc asks while the reply runs")
        try await wait("hint expired") { !store.stopArmed }
        try check(store.busy && !store.stopping, "the hint times out while the reply is still running")
        store.escapePressed()
        try check(store.stopArmed && !store.stopping && store.busy, "a late second Esc asks again instead of stopping")
        store.conversation.draft = "A newer job"
        store.send()
        try check(!store.stopArmed, "a new message clears the earlier Esc")
        store.escapePressed()
        store.stop()
        try check(!store.stopArmed, "clicking Stop clears the hint")
        try await wait("second stop") { !store.busy && !store.stopping }
        eve.hold = false
        store.escapePressed()
        try check(!store.stopArmed, "Esc does nothing while the team is idle")

        // settle by itself: a named question closes only itself.
        var twins = [Message(author: "Eve", text: "First", state: "completed"), Message(author: "Eve", text: "Second", state: "completed")]
        twins[0].ask = JasonAsk(question: "Ship it?", choices: ["Yes"])
        twins[1].ask = JasonAsk(question: "Ship it?", choices: ["Yes"])
        twins[0].ask?.dismissed = true
        let answer = JasonAsks.opening(author: "Eve", question: "Ship it?") + "Yes"
        JasonAsks.settle(&twins, withSent: answer, target: twins[0].id)
        try check(twins[1].ask?.isOpen == true, "a closed target never falls back")
        JasonAsks.settle(&twins, withSent: answer, target: UUID())
        try check(twins[1].ask?.isOpen == true, "a missing target never falls back")
        JasonAsks.settle(&twins, withSent: answer, recipients: ["Codex"])
        try check(twins[1].ask?.isOpen == true, "settle never closes for the wrong recipient")
        JasonAsks.settle(&twins, withSent: answer)
        try check(twins[1].ask?.answer == "Yes", "with no target, the newest matching question closes")
        print("ALL \(checks) CHECKS PASSED")
    }
}
