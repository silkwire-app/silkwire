import AppKit
import Foundation

// Beta 17, quiet the machinery: what a reply shows, what is saved, and exactly what the next teammate
// receives as history. The app's own store, room broker and web request checks; a synthetic library,
// teammates' words from this file and a synthetic web page. It reads only what c1e7cecf also has (the
// message as drawn, the saved library, each transport's prompt), so the same file runs on both.

@MainActor final class QuietTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [(request: String, text: String)] = []
    var stops = 0
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-quiet-" + UUID().uuidString, started: false); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { prompts.append((requestID.lowercased(), text)) }
    func stop() async throws { stops += 1; eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
    func say(_ text: String) { eventHandler?(.delta(text)) }
    /// A new message from the teammate in the same turn, as Codex and Claude send them.
    func instead(_ text: String) { eventHandler?(.replace(text)) }
    func end() { eventHandler?(.finished(status: "completed", message: nil)) }
}

@main @MainActor struct QuietMachineryTests {
    static var checks = 0, failures = 0
    static func check(_ value: Bool, _ label: String) {
        checks += 1
        if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
    }
    static func wait(_ label: @autoclosure () -> String, seconds: Double = 20, _ ready: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !ready() { guard Date() < deadline else { throw nativeFailure("Timed out: " + label()) }; try await Task.sleep(for: .milliseconds(5)) }
    }
    static let garbledWork = "<<WORK_PROJECT {oops-canary}>>"
    static let garbledRead = "<<READ_PROJECT {oops-canary}>>"
    static let search = #"<<READ_PROJECT {"action":"room_search","query":"earlier"}>>"#
    static func web(_ url: String = "https://page.example/") -> String { "<<INSPECT_WEB {\"url\":\"\(url)\"}>>" }
    static let paragraph = "I read the plan twice and the second step is the risky one, because it moves the folder first."
    static let answer = "The page defines both words in its second section."
    static let garbledWords = ["valid JSON", "stand alone", "malformed", "Send one request", "Send just", "oops-canary", "<<"]

    @MainActor fileprivate final class Room {
        let root: URL, store: ConversationStore, id: UUID
        var made: [String: [QuietTransport]] = [:]
        init(root: URL) throws {
            self.root = root
            let env = WorkspaceEnvironment(staging: true, library: root)
            var take: ((String, QuietTransport) -> Void)?
            store = ConversationStore(directory: root, transportFactory: { agent, _ in let t = QuietTransport(); take?(agent, t); return t }, environment: env, workspaceSandbox: env, sqlite: false)
            guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
            id = store.conversation.id
            take = { [weak self] agent, transport in self?.made[agent, default: []].append(transport) }
        }
        static func fresh(_ earlier: [Message] = [], level: AgentWebLevel = .publicWeb, sites: [String] = []) async throws -> Room {
            let root = SilkwireTemporary.directory.appendingPathComponent("quiet-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
            // A shared folder, so a workspace request gets as far as being read.
            let folder = root.appendingPathComponent("Sources/Fixture")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("Fixture\n".utf8).write(to: folder.appendingPathComponent("README.md"))
            for arguments in [["init"], ["add", "."], ["-c", "user.name=Fixture", "-c", "user.email=test@example.org", "commit", "-m", "Fixture"]] {
                let result = try await NativeProcess.run(executable: "/usr/bin/git", arguments: arguments, directory: folder, environment: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"])
                guard result.exitCode == 0 else { throw nativeFailure("Fixture repository") }
            }
            project.trustedStaging = true
            project.folders = [ProjectFolder(name: "Fixture", path: folder.path, bookmark: try folder.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess]), builderAllowed: true)]
            var room = Conversation(); room.projectID = project.id; room.title = "Breakroom"; room.recipient = "codex"; room.roomMembers = project.participants
            room.messages = [Message(author: "Jason", text: "An earlier question.", state: "sent"), Message(author: "Claude", text: "An earlier answer.", state: "completed")] + earlier
            var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: {
                var p = WorkspacePreferences(); p.completionChime = false; p.grok.created = false; p.chimeIn = false; p.readFirst = false; p.openFloor = true
                p.webInspectionSites = sites; p.agentWebLevels = ["eve": level, "claude": level, "codex": level].mapValues(\.rawValue)
                return p
            }())
            workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
            let made = try Room(root: root); try await made.connect(); return made
        }
        func connect() async throws {
            store.connect()
            try await QuietMachineryTests.wait("connected") { !store.connecting && ["eve", "claude", "codex"].allSatisfy { store.seats[$0]?.state == "connected" } }
        }
        var messages: [Message] { store.conversation.messages }
        func message(_ id: UUID) -> Message { messages.first { $0.id == id }! }
        func ask(_ words: String, of agent: String = "codex") async throws -> (reply: UUID, seat: QuietTransport) {
            store.conversation.recipient = agent; store.conversation.draft = words
            guard store.canSend else { throw nativeFailure("can't send: \(store.status)") }
            store.send()
            guard let request = messages.last(where: { $0.author == "Jason" && $0.text == words })?.requestId, let reply = messages.last(where: { $0.requestId == request && $0.author == names[agent] })?.id else { throw nativeFailure("no request") }
            func seat() -> QuietTransport? { made[agent]?.last { $0.prompts.contains { $0.request == request.lowercased() } } }
            try await QuietMachineryTests.wait("\(agent) has it") { seat() != nil }
            return (reply, seat()!)
        }
        /// What was sent so far ends with a request; Silkwire answers it or ends the reply.
        func step(_ seat: QuietTransport, _ reply: UUID) async throws {
            let before = seat.prompts.count
            try await Task.sleep(for: .milliseconds(160)); seat.end()
            try await QuietMachineryTests.wait("the request is answered; \(message(reply).state): \(message(reply).detail ?? "-") / \(message(reply).text.prefix(80))") { seat.prompts.count == before + 1 || ended(reply) }
            try await Task.sleep(for: .milliseconds(60))
        }
        func ended(_ reply: UUID) -> Bool { !["queued", "streaming"].contains(message(reply).state) }
        func done(_ reply: UUID, _ seat: QuietTransport) async throws {
            try await Task.sleep(for: .milliseconds(160)); seat.end()
            try await QuietMachineryTests.wait("done") { ended(reply) && !store.busy }
        }
        /// What each teammate is sent with the user's next message, word for word.
        func received() async throws -> [String: String] {
            var out: [String: String] = [:]
            for agent in ["claude", "eve", "codex"] {
                let (reply, seat) = try await ask("Next question for \(agent).", of: agent)
                out[agent] = seat.prompts.last!.text
                seat.say("Fine."); try await done(reply, seat)
            }
            return out
        }
        /// The room as the saved library holds it now.
        func saved(_ id: UUID) async throws -> Message? {
            _ = await store.saveDurably()
            return try JSONDecoder().decode(ConversationWorkspace.self, from: Data(contentsOf: root.appendingPathComponent("workspace.json"))).conversations.flatMap(\.messages).first { $0.id == id }
        }
        /// The library as it is on disk, opened by another Silkwire.
        func restarted() async throws -> Room {
            _ = await store.saveDurably()
            let copy = SilkwireTemporary.directory.appendingPathComponent("quiet-restart-" + UUID().uuidString)
            try FileManager.default.copyItem(at: root, to: copy); close()
            return try Room(root: copy)
        }
        func close() { store.shutdown(); try? FileManager.default.removeItem(at: root) }
    }
    /// The bubble: its words and every line Silkwire adds under them, except the closed Details.
    static func bubble(_ message: Message) -> String { let m = message.forDisplay; return [m.text, m.workspaceNotice, m.detail].compactMap { $0 }.joined(separator: "\n") }
    /// The closed Details, as saved or as drawn ("" where a build has none).
    static func details(_ message: Message) -> String {
        guard let data = try? JSONEncoder().encode(message.forDisplay), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let value = json["replyDetails"] as? [String: Any], let notes = value["notes"] as? [[String: Any]] else { return "" }
        return notes.map { [$0["text"] as? String, $0["sent"] as? String].compactMap { $0 }.joined(separator: "\n") }.joined(separator: "\n")
    }
    static func count(_ words: String, in text: String) -> Int { text.components(separatedBy: words).count - 1 }
    static func clean(_ text: String) -> Bool { !garbledWords.contains { text.contains($0) } }
    /// The part of a prompt that is the room's own history: from its first message on.
    static func history(_ prompt: String) -> String { prompt.range(of: "An earlier question.").map { String(prompt[$0.lowerBound...]) } ?? "" }
    static func checkHistory(_ got: [String: String], has: [String], not: [String], _ label: String) {
        for agent in ["claude", "eve", "codex"] {
            let text = history(got[agent] ?? "")
            let missing = has.filter { !text.contains($0) }, extra = not.filter { text.contains($0) }
            check(!text.isEmpty && missing.isEmpty && extra.isEmpty, "\(label): what \(agent) receives" + (missing.isEmpty && extra.isEmpty ? "" : " (missing \(missing), should not have \(extra.map { String($0.prefix(40)) }))"))
        }
    }

    static func main() async throws {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        NativeRoom.syntheticWebPage = { url in
            ["status": 200, "httpStatus": 200, "title": "Synthetic page", "finalURL": url.absoluteString, "viewport": "desktop", "text": "Two words are defined here.",
             "steps": [["step": 1, "ok": true, "clicked": "Definitions"]], "blocked": url.path == "/blocked" ? ["POST fetch https://tracker.example/collect", "beacon https://tracker.example/b"] : [String]()]
        }
        for part in [garbled, fragments, runaway, untouched, webChecks, older] { try await part() }
        print("QuietMachineryTests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }

    // MARK: 1. Garbled requests
    static func garbled() async throws {
        for (kind, bad) in [("workspace", garbledWork), ("read", garbledRead), ("web", "<<INSPECT_WEB {oops-canary}>>")] {
            let room = try await Room.fresh()
            let (reply, seat) = try await room.ask("Check the plan (\(kind)).")
            seat.say(paragraph); try await Task.sleep(for: .milliseconds(160))
            seat.instead(bad); try await room.step(seat, reply)
            check(room.message(reply).text == paragraph && clean(bubble(room.message(reply))), "\(kind): while it retries, the bubble has the paragraph and no machinery (\(bubble(room.message(reply)).debugDescription.prefix(260)))")
            check(details(room.message(reply)).contains("oops-canary") && details(room.message(reply)).contains("Send"), "\(kind): the request and its notice are in Details")
            check(!room.messages.contains { $0.author == "Web inspection" }, "\(kind): no card for it")
            seat.say(search); try await room.step(seat, reply)
            seat.say(answer); try await room.done(reply, seat)
            let final = room.message(reply)
            check(final.state == "completed" && bubble(final) == paragraph + "\n\n" + answer, "\(kind): a paragraph, a garbled request, a good retry: the paragraph and the answer, nothing else (\(bubble(final).debugDescription.prefix(260)))")
            check(details(final).contains("oops-canary"), "\(kind): Details still has the request at the end")
            let got = try await room.received()
            checkHistory(got, has: [paragraph, answer], not: ["oops-canary", "needs valid JSON with an action"], "\(kind), garbled then good")
            room.close()
        }
        // The paragraph and the garbled request in one message.
        do {
            let room = try await Room.fresh()
            let (reply, seat) = try await room.ask("Both at once.")
            seat.say(paragraph + "\n\n" + garbledWork); try await room.step(seat, reply)
            check(room.message(reply).text.trimmingCharacters(in: .newlines) == paragraph && clean(bubble(room.message(reply))), "a paragraph with a garbled request after it: the paragraph stays, the notice isn't in the bubble (\(bubble(room.message(reply)).debugDescription.prefix(260)))")
            seat.say(answer); try await room.done(reply, seat)
            check(room.message(reply).text.contains(paragraph) && room.message(reply).text.hasSuffix(answer) && room.message(reply).state == "completed", "and the answer follows it")
            room.close()
        }
        // Three times, with and without words first.
        for opening in [paragraph, ""] {
            let room = try await Room.fresh(), label = opening.isEmpty ? "with no words" : "after a paragraph"
            let (reply, seat) = try await room.ask("Three times.")
            if !opening.isEmpty { seat.say(opening); try await Task.sleep(for: .milliseconds(160)) }
            for _ in 1...3 where !room.ended(reply) { seat.instead(garbledWork); try await room.step(seat, reply) }
            try await wait("ended") { room.ended(reply) }
            let final = room.message(reply)
            check(final.state == "failed" && bubble(final) == (opening.isEmpty ? "" : opening) + "\nCodex couldn't finish this.", "garbled three times \(label): one plain line (\(bubble(final).debugDescription.prefix(300)))")
            check(details(final).contains("3 malformed requests in a row") && details(final).contains("oops-canary"), "\(label): what happened is in Details")
            check(seat.prompts.count == 3, "\(label): two corrections were sent, no more (\(seat.prompts.count))")
            let got = try await room.received()
            checkHistory(got, has: ["Three times."], not: ["oops-canary", "couldn't finish this", "malformed requests in a row"], "garbled three times \(label)")
            room.close()
        }
        // It gives up after one: no words at all.
        do {
            let room = try await Room.fresh()
            let (reply, seat) = try await room.ask("Gives up.")
            seat.say(garbledRead); try await room.step(seat, reply); seat.end()
            try await wait("ended") { room.ended(reply) }
            check(bubble(room.message(reply)).trimmingCharacters(in: .newlines) == "Codex couldn't finish this.", "a garbled request and then nothing: the same plain line (\(bubble(room.message(reply)).debugDescription.prefix(260)))")
            room.close()
        }
    }

    // MARK: 2. Words before a tool
    static func fragments() async throws {
        do {
            let room = try await Room.fresh()
            let (reply, seat) = try await room.ask("What does the page say?")
            seat.say("definitions?"); try await Task.sleep(for: .milliseconds(160))
            seat.instead(web()); try await room.step(seat, reply)
            check(bubble(room.message(reply)) == "definitions?", "“definitions?” stays while there is no answer")
            check(room.messages.filter { $0.author == "Web inspection" }.count == 1, "the web check ran")
            seat.say(answer); try await Task.sleep(for: .milliseconds(160))
            check(room.message(reply).forDisplay.text.contains(answer), "the answer shows as it is written")
            try await room.done(reply, seat)
            let final = room.message(reply)
            check(bubble(final) == answer, "with the answer there, only the answer is in the bubble (\(bubble(final).debugDescription))")
            check(details(final).contains("definitions?"), "“definitions?” is in Details")
            let saved = try await room.saved(reply)
            check(saved?.text == "definitions?\n\n" + answer, "the saved reply still has every word (\(saved?.text.debugDescription ?? "none"))")
            let got = try await room.received()
            checkHistory(got, has: [answer], not: ["definitions?"], "a fragment before a web check")
            let again = try await room.restarted()
            check(bubble(again.message(reply)) == answer && details(again.message(reply)).contains("definitions?") && again.message(reply).text.hasPrefix("definitions?"), "the same after a restart")
            again.close()
        }
        // No later answer.
        for (label, ending) in [("stopped", 0), ("a Pass", 1), ("nothing more", 2)] {
            let room = try await Room.fresh()
            let (reply, seat) = try await room.ask("No answer: \(label).")
            seat.say("definitions?"); try await Task.sleep(for: .milliseconds(160))
            seat.instead(search); try await room.step(seat, reply)
            if ending == 0 { room.store.stop(); try await wait("stopped") { room.ended(reply) } }
            else { if ending == 1 { seat.say("PASS") }; try await room.done(reply, seat) }
            check(room.message(reply).forDisplay.text.hasPrefix("definitions?"), "a fragment with no later answer stays (\(label): \(bubble(room.message(reply)).debugDescription))")
            room.close()
        }
        // Said on purpose: each stays, before a tool and then an answer.
        for said in [paragraph, "Let me look.", "Checking the page now", "on it", "one moment", "yes", "Definitions?", "why?", "42", "main.swift", "@claude definitions?", "定義？", "Short answer:\n\ndefinitions", "let me check the page", "checking the page"] {
            let room = try await Room.fresh()
            let (reply, seat) = try await room.ask("Say \(said.count) things.")
            seat.say(said); try await Task.sleep(for: .milliseconds(160))
            seat.instead(search); try await room.step(seat, reply)
            seat.say(answer); try await room.done(reply, seat)
            check(room.message(reply).forDisplay.text == said + "\n\n" + answer, "“\(said.prefix(40).replacingOccurrences(of: "\n", with: " "))” stays (\(room.message(reply).forDisplay.text.debugDescription.prefix(120)))")
            room.close()
        }
        // A fragment under a real paragraph; and a teammate who writes everything in lower case.
        do {
            let room = try await Room.fresh()
            let (reply, seat) = try await room.ask("Both kinds.")
            seat.say(paragraph + "\n\ndefinitions?"); try await Task.sleep(for: .milliseconds(160))
            seat.instead(web()); try await room.step(seat, reply)
            seat.say(answer); try await room.done(reply, seat)
            check(bubble(room.message(reply)) == paragraph + "\n\n" + answer, "a fragment under a paragraph goes, the paragraph stays (\(bubble(room.message(reply)).debugDescription.prefix(200)))")
            let (second, other) = try await room.ask("Lower case.", of: "eve")
            other.say("definitions?"); try await Task.sleep(for: .milliseconds(160))
            other.instead(search); try await room.step(other, second)
            other.say("they are in the second section."); try await room.done(second, other)
            check(room.message(second).forDisplay.text.hasPrefix("definitions?"), "a teammate who writes in lower case keeps it: it may be a sentence")
            room.close()
        }
        // Words that were never before a tool.
        do {
            let room = try await Room.fresh()
            let (reply, seat) = try await room.ask("No tool.")
            seat.say("definitions?\n\n" + answer); try await room.done(reply, seat)
            check(room.message(reply).forDisplay.text == "definitions?\n\n" + answer, "with no tool request, nothing moves")
            room.close()
        }
    }

    // MARK: 3. Runaway text
    static func runaway() async throws {
        let cases: [(String, String)] = [("dots", "."), ("dots and spaces", ". "), ("spaces", "          "), ("mixed marks", ".,;.,?!"), ("dots on lines", "...\n"), ("one letter", "aaaaaaaa"), ("a few letters", "ha ha "), ("emoji", "😂")]
        for (name, unit) in cases {
            let room = try await Room.fresh()
            let (reply, seat) = try await room.ask("Runaway: \(name).")
            seat.say(paragraph + "\n\n"); try await Task.sleep(for: .milliseconds(160))
            var sent = 0
            // A stream that never ends by itself: 20 characters or more at a time.
            let piece = String(repeating: unit, count: max(1, 20 / unit.count))
            while sent < 6000, !room.ended(reply) { seat.say(piece); sent += piece.count; try await Task.sleep(for: .milliseconds(1)) }
            let caught = room.ended(reply)
            check(caught && seat.stops == 1, "\(name): stopped while it was still streaming, after \(sent) characters (\(seat.stops) stops)")
            if !caught { try await room.done(reply, seat) } else { try await wait("idle") { !room.store.busy } }
            let final = room.message(reply)
            check(final.state == "interrupted" && final.detail?.contains("repeating") == true, "\(name): the reply says it was stopped, and why (\(final.state), \(final.detail ?? "-"))")
            check(final.forDisplay.text.count < paragraph.count + 10 && final.forDisplay.text.hasPrefix(paragraph), "\(name): collapsed on screen, the paragraph stays (\(final.forDisplay.text.count) characters shown of \(final.text.count))")
            check(final.text.count > paragraph.count + 200 && final.text.hasPrefix(paragraph), "\(name): nothing is deleted from the saved reply")
            // Spaces at the end of a message are never drawn, so there is nothing to say about them.
            check(details(final).contains("Repeated text left out") || final.forDisplay.text == paragraph, "\(name): Details says what was left out")
            let got = try await room.received()
            checkHistory(got, has: ["Runaway: \(name)."], not: [String(repeating: unit, count: max(4, 40 / unit.count))], "\(name)")
            let again = try await room.restarted()
            check(again.message(reply).forDisplay.text == final.forDisplay.text && again.message(reply).text == final.text, "\(name): the same after a restart")
            again.close()
        }
        // It arrives whole, and already finished; then the next message still works.
        do {
            let room = try await Room.fresh()
            let (reply, seat) = try await room.ask("All at once.")
            seat.say(answer + String(repeating: ".", count: 900)); seat.end()
            try await wait("ended") { room.ended(reply) && !room.store.busy }
            check(room.message(reply).forDisplay.text.count < answer.count + 5, "a runaway that arrives whole is collapsed too (\(room.message(reply).forDisplay.text.count))")
            let (next, other) = try await room.ask("And now?"); other.say(answer); try await room.done(next, other)
            check(room.message(next).state == "completed" && bubble(room.message(next)) == answer, "the next reply from the same teammate is normal")
            room.close()
        }
    }

    // MARK: 3. Never touched
    static func art() -> [(String, String)] {
        let pyramid = (0..<24).map { String(repeating: " ", count: 24 - $0) + String(repeating: "*", count: $0 * 2 + 1) }.joined(separator: "\n")
        let box = "+" + String(repeating: "-", count: 60) + "+\n" + Array(repeating: "|" + String(repeating: " ", count: 60) + "|", count: 40).joined(separator: "\n") + "\n+" + String(repeating: "-", count: 60) + "+"
        let dots = (0..<40).map { row in String((0..<40).map { ($0 + row) % 7 == 0 ? "o" : "." }) }.joined(separator: "\n")
        let spider = (1...12).map { _ in #"  /\  .-"" "-.  /\"# + "\n" + #" //\\/  ,,,  \//\\"# }.joined(separator: "\n")
        let table = "| step | state |\n|---|---|\n" + (1...200).map { _ in "| ... | ... |" }.joined(separator: "\n")
        return [
            ("long code", "Here:\n\n```\nlet zeros = \"" + String(repeating: "0", count: 3000) + "\"\n" + String(repeating: ".", count: 3000) + "\n" + String(repeating: "x\n", count: 900) + "```\n\nThat is all."),
            ("code still open", "Here:\n\n```text\n" + String(repeating: ".", count: 3000)),
            ("inline code", "The line is `" + String(repeating: ".", count: 600) + "` in the file."),
            ("a table", "The table:\n\n" + table + "\n\nDone."),
            ("a wide table", "|" + String(repeating: " a |", count: 90) + "\n|" + String(repeating: "---|", count: 90) + "\n|" + String(repeating: " . |", count: 90)),
            ("dividers", "One\n\n" + String(repeating: "-", count: 118) + "\n\nTwo\n\n" + String(repeating: "─", count: 300) + "\n\nThree\n\n" + String(repeating: "=", count: 300) + "\n\n" + String(repeating: "* ", count: 100)),
            ("a pyramid", "Look:\n\n" + pyramid), ("a box", "Look:\n\n" + box), ("a field of dots", "Look:\n\n" + dots), ("a spider", "Look:\n\n" + spider),
            ("ordinary dots", "Well... I wondered about that…… and then.... no. " + String(repeating: "Wait... ", count: 60)),
            ("a contents page", (1...60).map { "Chapter \($0) " + String(repeating: ".", count: 80) + " \($0 * 7)" }.joined(separator: "\n")),
            ("Morse code", String(repeating: "... --- ... / .- -... / ", count: 25)),
            ("a list of short lines", (1...200).map { "- \($0 % 2 == 0 ? "yes" : "no")" }.joined(separator: "\n")),
        ]
    }
    static func untouched() async throws {
        let room = try await Room.fresh()
        for (name, drawing) in art() {
            // Silkwire has always dropped the blank end of a reply.
            let text = drawing.trimmingCharacters(in: .whitespacesAndNewlines)
            let (reply, seat) = try await room.ask("Draw \(name).")
            var rest = Substring(text)
            while !rest.isEmpty { seat.say(String(rest.prefix(97))); rest = rest.dropFirst(97); await Task.yield() }
            try await Task.sleep(for: .milliseconds(60))
            check(!room.ended(reply) && seat.stops == 0, "\(name): never stopped while it streams")
            try await room.done(reply, seat)
            let final = room.message(reply)
            check(final.state == "completed" && final.text == text && final.forDisplay.text == text, "\(name): drawn exactly as written")
        }
        // History shortens very long messages by its own rules; the short ones arrive whole.
        let (_, seat) = try await room.ask("What did you draw?", of: "claude")
        let lines = history(seat.prompts.last!.text)
        check(lines.contains("in the file.") && lines.contains("and then.... no."), "and they are in history")
        check(JasonAsks.historyText(Message(author: "Codex", text: art()[0].1, state: "completed")) == art()[0].1, "word for word")
        room.close()
    }

    // MARK: 4. Web checks
    static func webChecks() async throws {
        do {
            let room = try await Room.fresh()
            let (reply, seat) = try await room.ask("Look at the page.")
            seat.say(web("https://page.example/blocked")); try await room.step(seat, reply)
            let card = room.messages.last { $0.author == "Web inspection" }
            check(card?.text.hasPrefix("**Codex inspected** https://page.example/blocked\nTitle: Synthetic page · HTTP 200 · desktop\n") == true, "the card opens with the same two lines as before")
            check(card?.text.contains("tracker.example") == true, "blocked requests are still saved with the card")
            check(!bubble(room.message(reply)).contains("browsing rules"), "blocked requests add no notice to the reply (\(bubble(room.message(reply)).debugDescription))")
            check(seat.prompts.last!.text.contains("tracker.example"), "the teammate is still told what was blocked")
            seat.say(answer); try await room.done(reply, seat)
            check(bubble(room.message(reply)) == answer, "only the answer is in the bubble")
            room.close()
        }
        // It fails: no card, the error in Details.
        do {
            let page = NativeRoom.syntheticWebPage; NativeRoom.syntheticWebPage = nil; defer { NativeRoom.syntheticWebPage = page }
            let room = try await Room.fresh()
            let (reply, seat) = try await room.ask("Look at a page that fails.")
            seat.say(web()); try await room.step(seat, reply)
            check(!room.messages.contains { $0.author == "Web inspection" }, "a failed check gets no card")
            check(details(room.message(reply)).contains("unavailable in tests"), "its error is in that teammate's reply, under Details (\(details(room.message(reply)).debugDescription.prefix(200)))")
            check(bubble(room.message(reply)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "and not in the bubble (\(bubble(room.message(reply)).debugDescription))")
            check(seat.prompts.last!.text.contains("unavailable in tests"), "the teammate is still told why")
            seat.say(answer); try await room.done(reply, seat)
            check(bubble(room.message(reply)) == answer, "the answer stands alone")
            let got = try await room.received()
            checkHistory(got, has: [answer], not: ["unavailable in tests"], "a failed web check")
            room.close()
        }
        // Refusals the user can act on still show.
        do {
            let room = try await Room.fresh(level: .allowed, sites: ["fine.example"])
            let (reply, seat) = try await room.ask("Look at a site that isn't allowed.")
            seat.say(web()); try await room.step(seat, reply)
            check(room.message(reply).forDisplay.workspaceNotice?.isEmpty == false && !room.messages.contains { $0.author == "Web inspection" }, "a site that isn't allowed still says so in the bubble, without a card (\(bubble(room.message(reply)).debugDescription))")
            seat.say(answer); try await room.done(reply, seat)
            let (second, other) = try await room.ask("Read a folder that isn't shared.")
            other.say(#"<<READ_PROJECT {"action":"read","folderId":"00000000-0000-4000-8000-000000000001","path":"secret.txt"}>>"#); try await room.step(other, second)
            check(room.message(second).forDisplay.workspaceNotice?.isEmpty == false, "a folder that isn't shared still says so (\(bubble(room.message(second)).debugDescription))")
            other.say(answer); try await room.done(second, other)
            check(room.message(second).forDisplay.workspaceNotice?.isEmpty == false, "and still does when the reply is done")
            room.close()
        }
    }

    // MARK: 5. Messages an older Silkwire saved
    static func older() async throws {
        let dots = String(repeating: ".", count: 700)
        func old(_ author: String, _ text: String, state: String = "completed", notice: String? = nil, detail: String? = nil) -> Message {
            var m = Message(author: author, text: text, state: state); m.workspaceNotice = notice; m.detail = detail; return m
        }
        let garbledNotice = "The request needs valid JSON with an action. Send one request like <<READ_PROJECT {\"action\":\"read\",\"folderId\":\"ID\",\"path\":\"file.md\"}>>"
        let refusal = "Silkwire has Web access switched off. Check Project settings and Permissions."
        let fragment = old("Claude", "definitions?\n\nOlder answer about the definitions."), notices = old("Codex", "Older answer with notices.", notice: garbledNotice + "\n" + refusal)
        let repeated = old("Eve", "Older answer that ran away" + dots), only = old("Eve", dots), stopped = old("Codex", "Older words kept.", state: "failed", detail: "Stopped after 3 malformed requests in a row. Work so far is kept. No further step ran.")
        let question = old("Claude", "Why?\n\nOlder answer to why."), mine = Message(author: "Jason", text: "definitions?\n\nMine stays." + dots, state: "sent")
        let failed = Message(author: "Web inspection", text: "**Codex inspected** https://page.example/\nNot inspected: The page did not finish loading within 20 seconds.", state: "failed")
        let all = [fragment, notices, repeated, only, stopped, question, mine, failed]
        let room = try await Room.fresh(all)
        check(bubble(room.message(fragment.id)) == "Older answer about the definitions." && details(room.message(fragment.id)).contains("definitions?"), "an older fragment shows under Details (\(bubble(room.message(fragment.id)).debugDescription))")
        check(bubble(room.message(notices.id)) == "Older answer with notices.\n" + refusal && details(room.message(notices.id)).contains("valid JSON"), "an older garbled notice moves, the refusal beside it stays (\(bubble(room.message(notices.id)).debugDescription.prefix(220)))")
        check(bubble(room.message(repeated.id)) == "Older answer that ran away…", "older repeated text is collapsed (\(bubble(room.message(repeated.id)).count) characters)")
        check(bubble(room.message(stopped.id)) == "Older words kept.\nCodex couldn't finish this." && details(room.message(stopped.id)).contains("3 malformed"), "an older stop after three garbled requests reads plainly (\(bubble(room.message(stopped.id)).debugDescription))")
        check(bubble(room.message(question.id)) == question.text && bubble(room.message(mine.id)) == mine.text, "a question said on purpose, and your own words, stay as they are")
        check(BehindTheScenes.hides(failed), "an older failed check is kept with the behind-the-scenes lines")
        let got = try await room.received()
        checkHistory(got, has: ["Older answer about the definitions.", "Older answer with notices.", "Older answer that ran away", "Older answer to why."], not: ["definitions?\\n\\nOlder", "definitions?\n\nOlder", "ran away..", "needs valid JSON with an action"], "older messages")
        for message in all {
            let saved = try await room.saved(message.id)
            check(saved?.text == message.text && saved?.workspaceNotice == message.workspaceNotice && saved?.detail == message.detail && saved?.state == message.state, "an older message is never rewritten (\(message.author): \(message.text.prefix(24).debugDescription))")
        }
        // Find marks the line the words are drawn on.
        do {
            let ui = RoomUI(), page = room.messages
            for words in ["definitions", "Older answer"] {
                let hits = ui.searchHits(page, query: words)
                let right = hits.allSatisfy { hit in
                    let lines = room.message(hit.messageID).forDisplay.text.components(separatedBy: "\n")
                    return lines.indices.contains(hit.line) && (lines[hit.line] as NSString).length >= NSMaxRange(hit.range) && (lines[hit.line] as NSString).substring(with: hit.range).lowercased() == words.lowercased()
                }
                check(!hits.isEmpty && right, "Find: each “\(words)” is on the line it is drawn on (\(hits.count))")
            }
        }
        // A one-teammate view of the room (OpenRouter), and a search of it.
        let member = OpenRouterRoomMember(agent: "openrouter:marie", sharing: .recentHistory, cutoff: .distantPast, addedAt: .distantPast, approved: room.messages.map(\.id), earlier: [])
        let lines = OpenRouterRoomShare.lines(all, for: member, agent: "openrouter:marie").map(\.content)
        check(lines.contains { $0.hasSuffix("Older answer about the definitions.") && !$0.contains("definitions?") } && lines.filter { $0.contains("definitions?") }.count == 1, "an OpenRouter teammate gets the same cleaned words")
        let yours = TeammateAuthors.promptLabel("Jason"), others = lines.filter { !$0.hasPrefix(yours) }
        check(!others.contains { $0.contains("....") } && lines.count == 5, "and no repeated text, nor a message that was only that (\(lines.map { $0.prefix(60) }))")
        let found = RoomHistorySearch.search(.init(roomID: room.id, title: "Breakroom", parts: [.init(messages: all, condensed: false, title: "Breakroom")], hidingAuthors: ["Claude", "Codex", "Eve"]), query: "ran away")
        let excerpt = ((found["results"] as? [[String: Any]])?.first?["excerpt"] as? String) ?? ""
        check(excerpt == "Older answer that ran away", "a teammate's search of the room gets no repeated text (\(excerpt.prefix(60)))")
        room.close()
    }
}
