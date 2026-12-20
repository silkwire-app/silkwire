import Foundation
import AppKit
import Darwin

/// Grok's live session when things go wrong, with the synthetic helper and library only:
/// killed helper, no way back, two rooms, a second send, pictures, idle release, a helper
/// without promptIds, a session the helper no longer has, and Stop.
@main struct GrokLiveSessionRecoveryTests {
    /// Grok's helper, the synthetic one too, always runs under its own sandbox-exec profile,
    /// and macOS refuses a second profile inside a sandboxed process ("sandbox_apply:
    /// Operation not permitted", exit 71). Say so plainly, with the folders, instead of timing out.
    @MainActor static func preflight(_ suite: String, folder: URL) async {
        print(suite + " test folder (must be writable): " + folder.path)
        print("Fixture root (TMPDIR from Scripts/test.swift): " + (ProcessInfo.processInfo.environment["TMPDIR"] ?? "unset"))
        guard NativeSandboxState.isSandboxed else { return }
        let probe = try? await NativeProcess.run(executable: "/usr/bin/sandbox-exec", arguments: ["-p", "(version 1)(allow default)(deny network*)", "/usr/bin/true"], directory: folder, environment: ["PATH": "/usr/bin:/bin"], timeoutSeconds: 5, outputLimit: 4096, boundedIO: true)
        guard probe?.exitCode != 0 else { return }
        print("SKIP " + suite + ": this process is inside a command sandbox, and macOS refused the nested sandbox Grok's helper must run in (sandbox-exec exit \(probe?.exitCode ?? -1): \((probe?.stderr ?? "").trimmingCharacters(in: .whitespacesAndNewlines))). Run it outside the sandbox; it needs write access to the folders above, /private/tmp and this checkout's output/tests.")
        exit(77)
    }
    @MainActor static var checks = 0
    @MainActor static var failures: [String] = []
    @MainActor static func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures.append(label); print("FAIL " + label) } }

    @MainActor final class Peer {
        let folder: URL, config: GrokHelperConfiguration
        init(_ base: URL, mode: String = "good") throws {
            folder = base.appendingPathComponent("peer-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let helper = folder.appendingPathComponent("grok")
            let python = ProviderPaths.firstExecutable(["/opt/homebrew/bin/python3", "/usr/bin/python3"])!
            try String(contentsOfFile: "Tests/Fixtures/grok_helper.py", encoding: .utf8).replacingOccurrences(of: "#!PYTHON_FIXTURE", with: "#!" + python).write(to: helper, atomically: true, encoding: .utf8)
            chmod(helper.path, 0o700)
            try mode.write(to: folder.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
            config = try GrokHelperConfiguration.fixture(executable: helper.path, root: folder)
        }
        func mode(_ name: String) throws { try name.write(to: folder.appendingPathComponent("mode"), atomically: true, encoding: .utf8) }
        func delay(_ seconds: Double) throws { try String(seconds).write(to: folder.appendingPathComponent("delay"), atomically: true, encoding: .utf8) }
        func prompts() -> [String] {
            ((try? String(contentsOf: folder.appendingPathComponent("prompts.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { try? JSONDecoder().decode(String.self, from: Data($0.utf8)) }
        }
        func records(_ method: String) -> [[String: Any]] {
            ((try? String(contentsOf: folder.appendingPathComponent("methods.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n")
                .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }.filter { $0["method"] as? String == method }
        }
        func promptPIDs() -> [Int] { records("prompt").compactMap { $0["pid"] as? Int } }
    }
    /// A synthetic library with one Grok room, driven through the real ConversationStore.
    @MainActor final class Room {
        let store: ConversationStore
        var transports: [NativeGrokTransport] = []
        init(_ base: URL, peer: Peer, maximumTurnDuration: Duration = NativeGrokTransport.maximumTurnDuration) throws {
            let library = base.appendingPathComponent("library-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"
            var project = Project(); project.name = "Synthetic Grok Project"; project.participants = ["grok"]
            var conversation = Conversation(); conversation.projectID = project.id; conversation.recipient = "grok"
            for index in 1...8 {
                conversation.messages.append(Message(author: "Jason", text: "Earlier synthetic question \(index).", state: "sent"))
                conversation.messages.append(Message(author: "Grok", text: "Earlier synthetic answer \(index).", state: "completed"))
            }
            try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))
            var made: [NativeGrokTransport] = []
            let config = peer.config
            store = ConversationStore(directory: library, transportFactory: { agent, _ in
                if agent == "grok" { let transport = NativeGrokTransport(configuration: config, maximumTurnDuration: maximumTurnDuration); made.append(transport); return transport }
                return UnavailableRemoteTestTransport(agent: agent)
            }, sqlite: false)
            self.made = { made }
        }
        private var made: () -> [NativeGrokTransport] = { [] }
        var transport: NativeGrokTransport? { made().last }
        func replies() -> [Message] { store.conversation.messages.filter { $0.author == "Grok" } }
        func completed() -> [Message] { replies().filter { $0.state == "completed" } }
        func wait(_ label: String, seconds: Double = 20, _ predicate: () -> Bool) async throws {
            let end = Date().addingTimeInterval(seconds)
            while !predicate() { guard Date() < end else { throw nativeFailure("Timed out: " + label + "; status " + store.status) }; try await Task.sleep(for: .milliseconds(10)) }
        }
        func start() async throws {
            await store.start()
            try await wait("connected") { !store.connecting && store.seats["grok"]?.state == "connected" }
        }
        @discardableResult func say(_ text: String) async throws -> Message? {
            let before = replies().filter { $0.state != "queued" && $0.state != "streaming" }.count
            store.conversation.draft = text; store.send()
            try await wait("reply to: " + text) { !store.busy && replies().filter { $0.state != "queued" && $0.state != "streaming" }.count == before + 1 }
            return replies().last
        }
    }
    static func exited(_ pid: Int) -> Bool { kill(pid_t(pid), 0) != 0 && errno == ESRCH }
    @MainActor static func waitExit(_ pid: Int) async throws {
        let end = Date().addingTimeInterval(10)
        while !exited(pid) { guard Date() < end else { throw nativeFailure("helper \(pid) did not exit") }; try await Task.sleep(for: .milliseconds(10)) }
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let old = GrokSeat.current, oldBrief = AgentBriefing.folderOverride
        defer { GrokSeat.activate(old); AgentBriefing.folderOverride = oldBrief }
        let base = try NativeTemporaryDirectory.createWorkspace()
        await preflight("GrokLiveSessionRecoveryTests", folder: base)
        AgentBriefing.folderOverride = base.appendingPathComponent("AboutYou")
        func word() -> String { "CODEWORD-" + String(Int.random(in: 1000...9999)) }

        // The room's terminal message and its connection light are independent.
        for (mode, reason) in [("structured-refusal", "refused"), ("unknown-provider-error", "-32123"), ("refusal-once", "refused")] {
            let peer = try Peer(base, mode: mode), room = try Room(base, peer: peer)
            try await room.start()
            let first = try await room.say("Synthetic rejected request")
            let detail = first?.detail ?? ""
            check(first?.state == "failed" && detail.contains(reason) && !detail.contains("PRIVATE"),
                  mode + ": shows the provider reason and protects private diagnostics")
            if mode == "unknown-provider-error" { check(detail.contains("HTTP 503"), "provider reports its structured HTTP status") }
            check(room.store.seats["grok"]?.state == "connected" && peer.prompts().count == 1,
                  mode + ": stays connected without resubmitting")
            let reply = try await room.say("Separate explicit user turn")
            let sessions = peer.records("prompt").compactMap { $0["session"] as? String }
            check(reply?.state == "completed" && reply?.text == "Synthetic Grok reply 🕸️",
                  mode + ": only the new reply reaches the next turn")
            check(sessions.count == 2 && Set(sessions).count == 1 && Set(peer.promptPIDs()).count == 1 &&
                  peer.records("launch").count == 1 && peer.records("authenticate").count == 1 &&
                  peer.records("session/new").count == 1 && peer.records("session/resume").isEmpty,
                  mode + ": both explicit prompts use the original helper and ACP session")
            room.store.disconnect()
        }
        do {
            let peer = try Peer(base, mode: "refusal-then-exit"), room = try Room(base, peer: peer)
            try await room.start()
            let reply = try await room.say("Synthetic refusal followed by independent exit")
            try await room.wait("physical exit after refusal") { room.store.seats["grok"]?.state == "disconnected" }
            check(reply?.detail?.contains("refused") == true && peer.prompts().count == 1,
                  "refusal-then-exit: turn retains its reason and the subsequent exit disconnects the room")
            room.store.disconnect()
        }
        for (mode, reason) in [("dead-session", "session is unavailable or expired"), ("drop-after-read", "Exit status 9")] {
            let peer = try Peer(base, mode: mode), room = try Room(base, peer: peer)
            try await room.start()
            let reply = try await room.say("Synthetic connection loss")
            check(room.store.seats["grok"]?.state == "disconnected" && reply?.detail?.contains(reason) == true &&
                  peer.records("session/prompt").count == 1 && peer.records("launch").count == 1,
                  mode + ": disconnected with cause and no replay")
            if mode == "dead-session" {
                let invalidated = peer.records("session-invalidated").first
                check(invalidated?["pid"] as? Int == peer.promptPIDs().first &&
                      invalidated?["session"] as? String == peer.records("session-opened").first?["session"] as? String &&
                      peer.records("provider-error-while-running").count == 1,
                      "dead session was removed and reported by the original running helper")
            }
            room.store.disconnect()
        }
        do {
            let peer = try Peer(base, mode: "steady-ceiling")
            let room = try Room(base, peer: peer, maximumTurnDuration: .seconds(1))
            try await room.start()
            let reply = try await room.say("Keep sending synthetic readings.")
            check(reply?.state == "unconfirmed" && reply?.text.hasPrefix("reading 0; reading 1; ") == true,
                  "room retains streamed reply text after reaching the ceiling")
            check(reply?.detail?.contains("maximum turn duration reached") == true && peer.prompts().count == 1,
                  "room shows the ceiling reason and sends no retry")
            check(room.store.seats["grok"]?.state == "connected", "ceiling is a turn ending in the room, not a connection error")
            room.transport?.close()
        }

        // 1. A killed helper reconnects before the next send, quietly, and the reply arrives.
        do {
            let peer = try Peer(base), room = try Room(base, peer: peer)
            try await room.start()
            let secret = word()
            try await room.say("Remember this. CODE WORD: \(secret). Reply OK.")
            let first = peer.promptPIDs().last ?? 0
            kill(pid_t(first), SIGKILL); try await waitExit(first)
            try await Task.sleep(for: .milliseconds(200))
            check(room.store.seats["grok"]?.state == "connected", "killed helper between turns: the seat stays connected (no alarm)")
            let reply = try await room.say("Please REPEAT THE CODE WORD.")
            let second = peer.promptPIDs().last ?? 0
            check(reply?.state == "completed" && reply?.text.contains(secret) == true, "killed helper: the next send reconnects first and Grok's reply arrives")
            check(second != first && !exited(second), "killed helper: a new helper process answered")
            check(peer.records("resumed").count == 1 && peer.records("session-opened").count == 1, "killed helper: the same session was resumed, not replaced")
            check(peer.prompts().last?.contains(secret) == false, "killed helper: only the gap was sent (the code word was not resent)")
            room.store.disconnect()
        }
        // 2. A session that can't reconnect shows disconnected, never a hang.
        for (label, breakIt) in [("sign-in expired", "authfail"), ("helper changed", "replace")] {
            let peer = try Peer(base), room = try Room(base, peer: peer)
            try await room.start()
            try await room.say("First message.")
            let pid = peer.promptPIDs().last ?? 0
            kill(pid_t(pid), SIGKILL); try await waitExit(pid)
            if breakIt == "replace" { try "#!/bin/sh\necho changed\n".write(to: peer.folder.appendingPathComponent("grok"), atomically: true, encoding: .utf8) } else { try peer.mode(breakIt) }
            let promptsBefore = peer.prompts().count
            let started = Date()
            room.store.conversation.draft = "Second message."; room.store.send()
            try await room.wait("\(label): settles", seconds: 15) { !room.store.busy && room.store.seats["grok"]?.state == "disconnected" }
            let message = room.replies().last
            check(room.store.seats["grok"]?.state == "disconnected" && Date().timeIntervalSince(started) < 15, "\(label): the room shows Grok disconnected within \(String(format: "%.1f", Date().timeIntervalSince(started))) s, not a hang")
            check(message?.state == "failed" && !(message?.detail ?? "").isEmpty, "\(label): Grok's reply is marked failed with a reason (\((message?.detail ?? "").prefix(90)))")
            check(peer.prompts().count == promptsBefore, "\(label): nothing was sent to Grok")
            if breakIt == "authfail" { check((message?.detail ?? "").contains("sign-in"), "sign-in expired: the reason names Grok's sign-in") }
            room.store.disconnect()
        }
        // 3. Two rooms get separate helpers and separate sessions; neither sees the other.
        do {
            let peer = try Peer(base)
            var rooms: [NativeRoom] = [], events: [[[String: Any]]] = [[], []], transports: [NativeGrokTransport] = []
            for index in 0..<2 {
                let room = NativeRoom(emit: { events[index].append($0) }, factory: { _, _ in let t = NativeGrokTransport(configuration: peer.config); transports.append(t); return t })
                await room.dispatch(["action": "connect", "conversationID": UUID().uuidString, "projectID": UUID().uuidString, "participants": ["grok"], "projectBrief": "Synthetic room \(index)"])
                rooms.append(room)
            }
            let secrets = [word(), word()]
            func settled(_ index: Int, _ request: String) -> Bool { events[index].contains { $0["type"] as? String == "settled" && $0["requestId"] as? String == request } }
            var history: [[[String: String]]] = [[], []]
            for (turn, text) in ["Room secret. CODE WORD: %@. Reply OK.", "Please REPEAT THE CODE WORD."].enumerated() {
                var requests: [String] = []
                for index in 0..<2 {
                    let request = UUID().uuidString; requests.append(request)
                    let message = text.replacingOccurrences(of: "%@", with: secrets[index])
                    await rooms[index].dispatch(["action": "send", "requestId": request, "text": message, "targets": ["grok"], "history": history[index], "historyTotal": history[index].count])
                    history[index].append(["author": "Jason", "text": message, "state": "sent"])
                }
                let end = Date().addingTimeInterval(15)
                while !(settled(0, requests[0]) && settled(1, requests[1])) { guard Date() < end else { throw nativeFailure("two rooms timed out") }; try await Task.sleep(for: .milliseconds(10)) }
                for index in 0..<2 {
                    let reply = events[index].last { $0["type"] as? String == "replace" && $0["requestId"] as? String == requests[index] }?["text"] as? String ?? ""
                    history[index].append(["author": "Grok", "text": reply, "state": "completed"])
                    if turn == 1 { check(reply.contains(secrets[index]) && !reply.contains(secrets[1 - index]), "room \(index + 1): Grok recalls only this room's code word") }
                }
            }
            let byPID = Dictionary(grouping: peer.records("prompt"), by: { $0["pid"] as? Int ?? 0 })
            let sessions = Set(peer.records("prompt").compactMap { $0["session"] as? String })
            check(transports.count == 2 && byPID.count == 2 && byPID.values.allSatisfy { $0.count == 2 }, "two rooms: two separate helper processes, each serving its own room's two turns")
            check(sessions.count == 2, "two rooms: two separate ACP sessions")
            let prompts = peer.prompts()
            check(!prompts.contains { $0.contains(secrets[0]) && $0.contains(secrets[1]) }, "two rooms: no outbound text ever carries the other room's code word")
            rooms.forEach { $0.close() }
        }
        // Two active rooms; A's replacement helper injects A's old prompt ID before its
        // new reply. Inspect streamed events as well as the final persisted replies.
        do {
            let a = try Peer(base, mode: "replay-after-resume"), b = try Peer(base)
            let roomA = try Room(base, peer: a), roomB = try Room(base, peer: b)
            try await roomA.start(); try await roomB.start()
            _ = try await roomA.say("CODE WORD: AMBER-18")
            _ = try await roomB.say("CODE WORD: BLUE-24")
            let firstPID = a.promptPIDs()[0]
            kill(pid_t(firstPID), SIGKILL); try await waitExit(firstPID)
            try b.delay(0.4)
            var streamed = "", bStreamed = ""
            let forward = roomA.transport!.eventHandler, forwardB = roomB.transport!.eventHandler
            roomA.transport!.eventHandler = { event in
                if case .delta(let text) = event { streamed += text }; forward?(event)
            }
            roomB.transport!.eventHandler = { event in
                if case .delta(let text) = event { bStreamed += text }; forwardB?(event)
            }
            roomB.store.conversation.draft = "REPEAT THE CODE WORD"; roomB.store.send()
            try await roomB.wait("room B helper received its concurrent turn") { b.prompts().count == 2 }
            let answer = try await roomA.say("REPEAT THE CODE WORD")
            try await roomB.wait("room B finished") { !roomB.store.busy }
            check(a.records("resumed").count == 1 && a.promptPIDs().last != firstPID, "A resumed after its helper crashed")
            check(answer?.text.contains("AMBER-18") == true && roomB.replies().last?.text.contains("BLUE-24") == true, "concurrent reconnect answers stayed in their respective rooms")
            check(!streamed.contains("STALE") && !streamed.contains("BLUE-24") && !bStreamed.contains("STALE") && !bStreamed.contains("AMBER-18") && roomA.replies().allSatisfy { !$0.text.contains("STALE") }, "old pre-reconnect reply excluded from both streams and saved history")
            roomA.store.disconnect(); roomB.store.disconnect()
        }
        // A queued pipe write cannot confirm an answer to a question card. Check
        // the actual room receipt after the helper reads a prompt and then exits.
        do {
            let peer = try Peer(base, mode: "eofgate")
            var events: [[String: Any]] = []
            let room = NativeRoom(emit: { events.append($0) }, factory: { _, _ in NativeGrokTransport(configuration: peer.config) })
            defer { room.close() }
            await room.dispatch(["action": "connect", "conversationID": UUID().uuidString, "projectID": UUID().uuidString, "participants": ["grok"]])
            let request = UUID().uuidString
            await room.dispatch(["action": "send", "requestId": request, "targets": ["grok"], "text": "Synthetic card answer", "answerDelivery": true])
            let deadline = Date().addingTimeInterval(10)
            while peer.prompts().isEmpty { guard Date() < deadline else { throw nativeFailure("fixture did not receive the answer") }; try await Task.sleep(for: .milliseconds(10)) }
            func receipts() -> [String] {
                events.filter { $0["type"] as? String == "answerDelivery" && $0["requestId"] as? String == request }.compactMap { $0["outcome"] as? String }
            }
            check(receipts().isEmpty, "queued Grok prompt has no premature confirmed receipt")
            try Data().write(to: peer.folder.appendingPathComponent("release-eof"))
            while receipts().isEmpty { guard Date() < deadline else { throw nativeFailure("room receipt missing") }; try await Task.sleep(for: .milliseconds(10)) }
            check(receipts() == ["unconfirmed"] && peer.prompts().count == 1, "failed partial answer has one uncertain receipt and one prompt")
        }
        // 4. One turn in flight per room: a second send waits for the first, then uses the same helper.
        do {
            let peer = try Peer(base), room = try Room(base, peer: peer)
            try await room.start()
            try peer.delay(1.2)
            room.store.conversation.draft = "First, slow."; room.store.send()
            try await room.wait("first prompt reached Grok") { peer.prompts().count == 1 }
            room.store.conversation.draft = "Second, sent while the first is running."; room.store.send()
            try await Task.sleep(for: .milliseconds(500))
            check(peer.prompts().count == 1 && room.store.busy, "a second send waits: Grok's helper has only the first prompt while it runs")
            try peer.delay(0)
            try await room.wait("both replies", seconds: 20) { !room.store.busy && room.completed().count >= 10 }
            let pids = peer.promptPIDs()
            check(peer.prompts().count == 2 && peer.prompts()[1].contains("Second, sent while"), "the second message is sent after the first reply ends")
            check(pids.count == 2 && pids[0] == pids[1], "both turns used the same live helper")
            check(room.completed().suffix(2).count == 2, "both replies completed")
            room.store.disconnect()
        }
        // 5. Pictures: a continuation in a live session sends only its new pictures; the
        // originals are already in the session and are not counted again.
        do {
            let peer = try Peer(base)
            let folder = base.appendingPathComponent("project-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "SYNTHETIC_PROJECT_TEXT\n".write(to: folder.appendingPathComponent("readme.txt"), atomically: true, encoding: .utf8)
            var events: [[String: Any]] = [], made: [NativeGrokTransport] = []
            let room = NativeRoom(emit: { events.append($0) }, factory: { _, _ in let t = NativeGrokTransport(configuration: peer.config); made.append(t); return t })
            await room.dispatch(["action": "connect", "conversationID": UUID().uuidString, "projectID": UUID().uuidString, "participants": ["grok"], "projectBrief": "Pictures", "projectFolders": [["id": "one", "name": "Synthetic", "root": folder.path]]])
            try JSONEncoder().encode(["<<READ_PROJECT " + (try nativeJSON(["action": "read", "folderId": "one", "path": "readme.txt"])) + ">>", "Read it; the picture shows a synthetic square."]).write(to: peer.folder.appendingPathComponent("responses.json"))
            let png = Data([137, 80, 78, 71, 13, 10, 26, 10]) + Data(repeating: 7, count: 900_000)
            let request = UUID().uuidString
            await room.dispatch(["action": "send", "requestId": request, "text": "Look at this picture and read the readme.", "targets": ["grok"], "attachments": [["name": "square.png", "mimeType": "image/png", "data": png.base64EncodedString()]]])
            let end = Date().addingTimeInterval(15)
            while !events.contains(where: { $0["type"] as? String == "settled" && $0["requestId"] as? String == request }) { guard Date() < end else { throw nativeFailure("picture turn timed out") }; try await Task.sleep(for: .milliseconds(10)) }
            let prompts = peer.records("prompt")
            check(prompts.count == 2 && prompts.map { $0["images"] as? Int ?? -1 } == [1, 0], "the first prompt carries the picture; the host continuation in the same session does not resend it (6008c72 resent it: [1, 1])")
            check(made.last?.sessionImages == 1 && made.last?.sessionImageBytes == png.count, "the live session counts the picture once (\(made.last?.sessionImages ?? -1) image, \(made.last?.sessionImageBytes ?? -1) bytes)")
            check(Set(prompts.compactMap { $0["pid"] as? Int }).count == 1, "the continuation used the same helper")
            room.close()
        }
        // 6. Idle release: a helper left idle is shut down; the next send resumes the session.
        do {
            let saved = NativeGrokTransport.idleReleaseSeconds; NativeGrokTransport.idleReleaseSeconds = 0.4
            defer { NativeGrokTransport.idleReleaseSeconds = saved }
            let peer = try Peer(base), room = try Room(base, peer: peer)
            try await room.start()
            let secret = word()
            try await room.say("Idle test. CODE WORD: \(secret). Reply OK.")
            let first = peer.promptPIDs().last ?? 0
            try await waitExit(first)
            check(room.store.seats["grok"]?.state == "connected", "idle release: the helper exits on its own and the seat stays connected")
            let reply = try await room.say("Please REPEAT THE CODE WORD.")
            check(reply?.text.contains(secret) == true && peer.records("resumed").count == 1 && peer.prompts().last?.contains(secret) == false, "idle release: the next send resumes the same session and sends only the gap")
            room.store.disconnect()
        }
        // 7. A helper that reports no promptIds can't be fenced: each turn ends its process,
        // and the next turn catches up in a new session.
        do {
            let peer = try Peer(base, mode: "nopromptid"), room = try Room(base, peer: peer)
            try await room.start()
            let secret = word()
            try await room.say("Unfenced. CODE WORD: \(secret). Reply OK.")
            let first = peer.promptPIDs().last ?? 0
            try await waitExit(first)
            let reply = try await room.say("Please REPEAT THE CODE WORD.")
            check(peer.promptPIDs().last != first && peer.records("session-opened").count == 2, "no promptIds: a new session fences anonymous old output")
            check(reply?.text.contains(secret) == true && peer.prompts().last?.contains(secret) == true, "no promptIds: full catch-up preserves the room in the new session")
            room.store.disconnect()
        }
        // 8. Resume refused keeps the conversation. Turn 1 carries the code word; turn 2 is
        // gap-only (no code word), so a gap-only packet after the refusal would lack it. The
        // packet sent INTO THE NEW SESSION must carry the earlier conversation (checked on the
        // packet, not on Grok's answer).
        do {
            let peer = try Peer(base), room = try Room(base, peer: peer)
            try await room.start()
            let secret = word()
            try await room.say("Gone. CODE WORD: \(secret). Reply OK.")
            try await room.say("An ordinary second turn.")
            check(peer.prompts().last?.contains(secret) == false, "resume refused, setup: turn 2 was gap-only (no code word)")
            let first = peer.promptPIDs().last ?? 0
            kill(pid_t(first), SIGKILL); try await waitExit(first)
            try peer.mode("resumegone")
            let reply = try await room.say("Turn 3 after the helper lost the session.")
            let opened = peer.records("session-opened").compactMap { $0["session"] as? String }
            let prompts = peer.prompts(), records = peer.records("prompt")
            let intoNew = zip(records, prompts).filter { ($0.0["session"] as? String) == opened.last }.map(\.1)
            check(peer.records("resume-refused").count == 1 && opened.count == 2 && opened[0] != opened[1], "resume refused: a new session is opened")
            check(intoNew.count == 1 && intoNew[0].contains(secret), "resume refused: the packet sent into the new session contains turn 1's code word")
            check(intoNew.first?.contains("SHARED ROOM HISTORY") == true && intoNew.first?.contains("An ordinary second turn.") == true && intoNew.first?.contains("Earlier synthetic question 3.") == true, "resume refused: that packet is the full catch-up (earlier history, both turns), not the gap")
            check(reply?.state == "completed" && room.store.seats["grok"]?.state == "connected", "resume refused: the reply arrives and Grok stays connected")
            room.store.disconnect()
        }
        // 8b. Resume refused AND no new session can be opened: the room shows Grok disconnected.
        do {
            let peer = try Peer(base), room = try Room(base, peer: peer)
            try await room.start()
            try await room.say("First message.")
            let first = peer.promptPIDs().last ?? 0
            kill(pid_t(first), SIGKILL); try await waitExit(first)
            try peer.mode("resumegone-nonew")
            let before = peer.prompts().count, started = Date()
            room.store.conversation.draft = "Second message."; room.store.send()
            try await room.wait("no new session: settles", seconds: 15) { !room.store.busy && room.store.seats["grok"]?.state == "disconnected" }
            let message = room.replies().last
            check(peer.records("resume-refused").count == 1 && peer.records("session-new-refused").count == 1, "no new session: resume and session/new were both refused")
            check(room.store.seats["grok"]?.state == "disconnected" && message?.state == "failed" && !(message?.detail ?? "").isEmpty, "no new session: the room shows Grok disconnected within \(String(format: "%.1f", Date().timeIntervalSince(started))) s, reply failed with a reason (\((message?.detail ?? "").prefix(80)))")
            check(peer.prompts().count == before, "no new session: nothing was sent")
            room.store.disconnect()
        }
        // Stop while the helper is opening a session, before any prompt exists.
        do {
            let peer = try Peer(base, mode: "hold-session"), room = try Room(base, peer: peer)
            try await room.start()
            room.store.conversation.draft = "Stop this pending send"; room.store.send()
            try await room.wait("helper is opening a session") { !peer.records("session/new").isEmpty }
            room.store.stop()
            try await room.wait("pre-dispatch Stop settled") { !room.store.busy && !room.store.stopping }
            check(peer.prompts().isEmpty && room.store.seats["grok"]?.state == "connected", "pre-dispatch Stop sends nothing and keeps Grok connected")
            try peer.mode("good")
            let next = try await room.say("Next explicit message")
            check(next?.state == "completed" && peer.prompts().count == 1, "next explicit send reconnects cleanly after a pre-dispatch Stop")
            room.store.disconnect()
        }
        // 9. Stop mid-turn ends that helper; the next send opens a session with a full catch-up.
        do {
            let peer = try Peer(base), room = try Room(base, peer: peer)
            try await room.start()
            let secret = word()
            try await room.say("Stop test. CODE WORD: \(secret). Reply OK.")
            try peer.delay(5)
            room.store.conversation.draft = "A slow one that gets stopped."; room.store.send()
            try await room.wait("slow prompt reached Grok") { peer.prompts().count == 2 }
            let slow = peer.promptPIDs().last ?? 0
            room.store.stop()
            try await room.wait("Stop settled") { !room.store.busy }
            check(exited(slow) && room.store.seats["grok"]?.state == "connected", "Stop ends the helper's turn and process; the seat stays connected")
            try peer.delay(0)
            let reply = try await room.say("Please REPEAT THE CODE WORD.")
            check(reply?.state == "completed" && peer.records("session-opened").count == 2, "after Stop the next send uses a new session for the unfinished prompt")
            check(peer.prompts().last?.contains(secret) == true, "after Stop the next send re-sends the full catch-up (the stopped turn's state is uncertain)")
            room.store.disconnect()
        }
        print("\(checks - failures.count)/\(checks) Grok live-session recovery checks passed")
        if !failures.isEmpty { print("FAILED: " + failures.joined(separator: "; ")); exit(1) }
    }
}
