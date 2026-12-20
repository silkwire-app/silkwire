import Foundation
import AppKit
import SwiftUI

// Synthetic transports and temporary JSON/SQLite libraries only.
@MainActor final class SelectionTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    var prompts: [String] = []
    var answer = "Plain reply"
    var deliveryError: String?
    var deliveryDelay = 0
    /// Keeps a reply running until stopped, so a test can outlast the Esc hint.
    var hold = false
    init(_ agent: String) { self.agent = agent }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: "fixture-" + agent, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        if deliveryDelay > 0 { try await Task.sleep(for: .milliseconds(deliveryDelay)) }
        if let deliveryError { throw nativeFailure(deliveryError) }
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


@main struct AnswerRecipientSelectionTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if !value { failures += 1 }
            print((value ? "PASS: " : "FAIL: ") + label)
        }
        func wait(_ label: String, _ predicate: () -> Bool) async throws {
            for _ in 0..<1000 {
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw nativeFailure("Timed out: " + label)
        }
        for sql in [false, true] {
            let label = sql ? "SQLite" : "JSON"
            let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("AnswerSelection-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var project = Project(); project.name = "Selection fixture"; project.participants = ["eve", "claude", "codex"]
            var room = Conversation(); room.projectID = project.id; room.recipient = ""; room.conversationRounds = 1
            var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project]); workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
            let environment = WorkspaceEnvironment(staging: true, library: root)
            var made: [String: SelectionTransport] = [:]
            var store: ConversationStore! = ConversationStore(directory: root, transportFactory: { agent, _ in
                let t = SelectionTransport(agent); made[agent] = t; return t
            }, environment: environment, workspaceSandbox: environment, sqlite: sql)
            check(store.storageError == nil && store.savesToSQLite == sql, label + ": requested storage is active")
            store.completionHandler = { _ in }; store.builderCompletionHandler = {}
            await store.start()
            try await wait("connected") { !store.connecting && project.participants.allSatisfy { store.seats[$0]?.state == "connected" } }
            func question(_ author: String = "Claude") -> UUID {
                var message = Message(author: author, text: "Please choose.", state: "completed")
                message.ask = JasonAsk(question: "Same question?", choices: ["Yes", "No"])
                store.conversation.messages.append(message)
                return message.id
            }
            func ask(_ id: UUID) -> JasonAsk? { store.conversation.messages.first { $0.id == id }?.ask }
            func counts() -> [String: Int] { made.mapValues { $0.prompts.count } }
            func delivered(_ action: () -> Void) async throws {
                let before = store.conversation.messages.filter { $0.author == "Jason" && $0.state == "sent" }.count
                action()
                try await wait("answer settled") {
                    !store.busy && store.conversation.messages.filter { $0.author == "Jason" && $0.state == "sent" }.count == before + 1
                }
            }
            func recoverFixtureAsker() async throws {
                made["claude"]?.deliveryError = nil
                store.recoverAgent("claude")
                try await wait("synthetic asker recovered") { !store.connecting && store.seats["claude"]?.state == "connected" }
            }
            func recipients(_ before: [String: Int], _ expected: Set<String>, _ step: String) {
                check(Set(made.keys.filter { made[$0]!.prompts.count == before[$0]! + 1 }) == expected &&
                      made.keys.allSatisfy { made[$0]!.prompts.count == before[$0]! + (expected.contains($0) ? 1 : 0) }, label + ": " + step)
            }
            for agent in project.participants { store.toggleRecipient(agent) }
            let first = question(), second = question()
            let all = store.conversation.recipient
            var before = counts()
            try await delivered { store.answerAsk(first, with: "Yes") }
            check(store.conversation.recipient == all && Set(store.selectedRecipients) == Set(project.participants), label + ": choice keeps Eve, Claude and Codex selected")
            recipients(before, ["claude"], "choice reaches only Claude with all three selected")
            check(ask(first)?.answer == "Yes" && ask(second)?.isOpen == true, label + ": choice closes only the linked question")

            store.conversation.draft = "Existing words"
            store.answerAskInOwnWords(second)
            let opening = JasonAsks.opening(author: "Claude", question: "Same question?")
            check(store.conversation.recipient == all && Set(store.selectedRecipients) == Set(project.participants), label + ": own words keeps all three selected")
            check(store.conversation.draft == opening + "Existing words", label + ": own words keeps the question opening and draft")
            check(store.openRoomState.answering == "Claude" && store.conversation.draftAskID == second, label + ": composer visibly identifies Claude and the exact draft question")
            before = counts()
            try await delivered { store.send() }
            recipients(before, ["claude"], "consecutive own-words answer reaches only Claude")
            check(ask(first)?.answer == "Yes" && ask(second)?.answer == "Existing words", label + ": consecutive answers keep their distinct question links")

            // Chips are for the next ordinary message; an answer never consults them.
            store.conversation.draft = "Ordinary follow-up"
            before = counts()
            try await delivered { store.send() }
            recipients(before, Set(project.participants), "next ordinary message still reaches the selected three")
            check(store.openRoomState.answering == nil && store.conversation.draftAskID == nil, label + ": answer routing ends with its one draft")
            store.conversation.recipient = "codex"
            let unselected = question()
            store.seats["codex"]?.state = "disconnected"
            before = counts()
            try await delivered { store.answerAsk(unselected, with: "No") }
            recipients(before, ["claude"], "choice reaches unselected Claude even with selected Codex disconnected")
            check(store.conversation.recipient == "codex" && ask(unselected)?.answer == "No", label + ": unselected asker receives answer without changing chips")
            store.reopenAsk(unselected)
            store.answerAskInOwnWords(unselected)
            check(store.conversation.recipient == "codex" && store.conversation.draft == opening && store.openRoomState.answering == "Claude", label + ": own words visibly targets unselected Claude without changing chips")
            store.conversation.draft += "To Claude"
            check(store.canSend, label + ": only the asker's connection matters for an answer draft")
            before = counts()
            try await delivered { store.send() }
            recipients(before, ["claude"], "own words goes only to unselected Claude")
            check(ask(unselected)?.answer == "To Claude" && store.conversation.recipient == "codex", label + ": own words settles its question and keeps chips")
            store.seats["codex"]?.state = "connected"

            store.conversation.recipient = ""
            store.reopenAsk(unselected)
            before = counts()
            try await delivered { store.answerAsk(unselected, with: "Yes") }
            recipients(before, ["claude"], "choice reaches asker even when every chip is unselected")
            check(store.conversation.recipient.isEmpty, label + ": empty chip selection remains empty")

            // Every refusal names its cause, sends nothing, and keeps words and question.
            store.reopenAsk(unselected)
            store.conversation.draft = "Keep these words"
            store.seats["claude"]?.state = "disconnected"
            before = counts()
            store.answerAsk(unselected, with: "Yes")
            check(store.status.contains("Claude isn't connected") && ask(unselected)?.isOpen == true && store.conversation.draft == "Keep these words" && counts() == before, label + ": disconnected choice explains cause and preserves question and draft")
            store.answerAskInOwnWords(unselected)
            let kept = store.conversation.draft
            store.send()
            check(store.status.contains("Claude isn't connected") && store.openRoomState.answerProblem?.contains("Claude isn't connected") == true && !store.canSend && store.conversation.draft == kept && ask(unselected)?.isOpen == true && counts() == before, label + ": disconnected own-words answer has visible error and keeps draft")
            store.seats["claude"]?.state = "connected"
            for (reason, prepare, reset) in [
                ("Saving is unavailable", { store.storageError = "Synthetic storage error" }, { store.storageError = nil }),
                ("Builder", { store.builderRunning = true }, { store.builderRunning = false }),
                ("still connecting", { store.connecting = true }, { store.connecting = false }),
                ("Stop is still finishing", { store.stopping = true }, { store.stopping = false }),
                ("archived", { store.conversation.archived = true }, { store.conversation.archived = false })
            ] as [(String, () -> Void, () -> Void)] {
                prepare()
                store.answerAsk(unselected, with: "Yes")
                check(store.status.contains(reason) && store.conversation.draft == kept && ask(unselected)?.isOpen == true && counts() == before, label + ": choice names " + reason)
                store.send()
                check(store.status.contains(reason) && store.openRoomState.answerProblem?.contains(reason) == true && store.conversation.draft == kept && ask(unselected)?.isOpen == true && counts() == before, label + ": own words names " + reason)
                reset()
            }
            store.conversation.draft = opening + String(repeating: "x", count: 24001)
            store.send()
            check(store.status.contains("too long") && store.openRoomState.answerProblem?.contains("too long") == true && ask(unselected)?.isOpen == true && counts() == before, label + ": long answer gives a visible reason and stays in the composer")
            store.conversation.draft = kept
            // A failure after dispatch reservation must restore the same draft target.
            let writer = store.persistenceWriter
            if !sql {
                store.persistenceWriter = { _, _ in throw nativeFailure("Synthetic write failure") }
                store.send()
                try await wait("failed answer restored") { !store.busy && store.storageError != nil }
                check(store.conversation.draft == kept && store.conversation.draftAskID == unselected && ask(unselected)?.isOpen == true && counts() == before && !store.status.isEmpty, label + ": failed durable save restores answer text and target")
                store.persistenceWriter = writer; store.storageError = nil
            }
            before = counts()
            try await delivered { store.send() }
            recipients(before, ["claude"], "retry reaches only the asker with chips still empty")
            check(store.conversation.recipient.isEmpty && ask(unselected)?.answer == "Keep these words", label + ": retry settles original question without selecting anyone")

            // Room acceptance is not provider delivery: a transport error cannot close the ask.
            let deliveryFailed = question()
            store.conversation.draft = "Unrelated draft"
            made["claude"]?.deliveryError = "Synthetic provider refused delivery"
            store.answerAsk(deliveryFailed, with: "Yes")
            try await wait("choice delivery failure") { !store.busy && store.status.contains("Synthetic provider refused delivery") }
            check(ask(deliveryFailed)?.isOpen == true && store.conversation.draft == "Unrelated draft" && store.status.contains("Claude"), label + ": choice delivery failure names reason and keeps question and unrelated draft")
            try await recoverFixtureAsker()
            made["claude"]?.deliveryError = "Synthetic provider refused delivery"
            store.answerAskInOwnWords(deliveryFailed)
            store.send()
            try await wait("own-words delivery failure") { !store.busy && store.status.contains("Synthetic provider refused delivery") }
            check(ask(deliveryFailed)?.isOpen == true && store.conversation.draft.isEmpty && store.conversation.draftAskID == nil && store.conversation.recipient.isEmpty && store.status.contains("Delivery to Claude unconfirmed"), label + ": thrown send stays unconfirmed without restoring a possibly delivered answer")
            try await recoverFixtureAsker()
            before = counts()
            store.send()
            check(counts() == before && ask(deliveryFailed)?.isOpen == true, label + ": recovery never resends the unconfirmed answer")
            store.answerAskInOwnWords(deliveryFailed)
            store.conversation.draft += "Unrelated draft"
            try await delivered { store.send() }
            recipients(before, ["claude"], "explicit new answer goes only to Claude")
            check(ask(deliveryFailed)?.answer == "Unrelated draft", label + ": confirmed provider delivery closes the question")

            let earlier = question(), later = question("Codex")
            store.conversation.recipient = all
            store.answerAskInOwnWords(earlier)
            store.conversation.draft += "Earlier answer"
            made["claude"]?.deliveryError = "Synthetic delayed delivery failure"
            made["claude"]?.deliveryDelay = 100
            store.send()
            store.answerAskInOwnWords(later)
            store.conversation.draft += "Later answer"
            let laterDraft = store.conversation.draft
            try await wait("earlier failure with later draft") { !store.busy && store.status.contains("Synthetic delayed delivery failure") }
            check(store.conversation.draft == laterDraft && store.conversation.draftAskID == later && store.openRoomState.answering == "Codex" && store.conversation.recipient == all, label + ": failed earlier answer never retargets the next answer draft")
            check(ask(earlier)?.isOpen == true && store.conversation.messages.contains { $0.author == "Jason" && $0.state == "unconfirmed" && $0.text.hasSuffix("Earlier answer") }, label + ": unconfirmed earlier answer and its open question are retained")
            made["claude"]?.deliveryError = nil; made["claude"]?.deliveryDelay = 0
            before = counts()
            try await delivered { store.send() }
            recipients(before, ["codex"], "next answer after an earlier failure still goes only to its own asker")
            check(ask(later)?.answer?.hasSuffix("Later answer") == true && ask(earlier)?.isOpen == true && store.conversation.recipient == all, label + ": consecutive different askers keep question links and chips")

            try await recoverFixtureAsker()
            // A focused room uses only its own teammate, even with a legacy team value.
            store.conversation.focusedAgent = "claude"; store.conversation.recipient = "team"
            let focusedFirst = question(), focusedSecond = question()
            before = counts()
            try await delivered { store.answerAsk(focusedFirst, with: "No") }
            recipients(before, ["claude"], "one-on-one choice reaches only Claude")
            store.answerAskInOwnWords(focusedSecond)
            check(store.conversation.focusedAgent == "claude" && store.conversation.recipient == "team" && store.selectedRecipients == ["claude"], label + ": one-on-one own words preserves selection")
            store.conversation.draft += "Focused answer"
            before = counts()
            try await delivered { store.send() }
            recipients(before, ["claude"], "consecutive one-on-one answer reaches only Claude")
            check(ask(focusedFirst)?.answer == "No" && ask(focusedSecond)?.answer == "Focused answer", label + ": one-on-one answers keep both question links")
            store.reopenAsk(focusedSecond)
            store.answerAskInOwnWords(focusedSecond)
            store.conversation.draft += "Saved answer"
            _ = await store.saveDurably()
            let restored = try JSONDecoder().decode(Conversation.self, from: JSONEncoder().encode(store.conversation))
            check(restored.draftAskID == focusedSecond && restored.draft == store.conversation.draft && restored.recipient == "team", label + ": saved answer retains its target and original chip value")
            store.shutdown(); _ = await store.saveDurably()
            weak var previous = store
            store = nil
            try await wait("fixture library lock released") { previous == nil }
            let reopened = ConversationStore(directory: root, transportFactory: { agent, _ in SelectionTransport(agent) }, environment: environment, workspaceSandbox: environment, sqlite: sql)
            check(reopened.conversation.draftAskID == focusedSecond && reopened.openRoomState.answering == "Claude" && reopened.conversation.recipient == "team", label + ": reopening retains the answer cue, target and chip selection without connecting")
            reopened.shutdown(); _ = await reopened.saveDurably()
            try FileManager.default.removeItem(at: root)
        }
        if let folder = ProcessInfo.processInfo.environment["ANSWER_RENDER_DIR"] {
            let renderer = ImageRenderer(content: DraftAnswerNotice(author: "Claude", problem: "Your answer wasn't sent. Claude isn't connected. Your draft is kept.").padding(14).frame(width: 480).background(Color.black).environment(\.colorScheme, .dark))
            renderer.scale = 2
            guard let image = renderer.nsImage, let data = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) else { throw nativeFailure("Could not render draft cue") }
            try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("answering-claude.png"))
        }
        print("AnswerRecipientSelectionTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
