import Foundation
import AppKit

/// LIVE, opt-in only (SILKWIRE_LIVE_GROK=1): the real signed-in Grok helper, driven through
/// NativeRoom's real packet path (NativeRoom.swift promptPlan → NativeGrokTransport.swift
/// GrokWelcomeWagon.packet) in two SYNTHETIC rooms: a small one-on-one, and a group room
/// that fills every context cap. Five turns each. For every turn it logs the bytes sent to
/// Grok and the time from Silkwire handing him the turn (not from Send) to his first word.
/// The same file runs on 6008c72 with the LIVE-ONLY blocks removed (no GrokLiveSession there).
@main struct GrokLiveTimingTests {
    struct Sample: Codable { var room: String; var turn: Int; var bytes: Int; var firstWord: Double?; var firstSeen: Double?; var done: Double?; var handover: Double; var mode: String; var reply: String; var detail: String }
    /// Stand-in for the other teammates of the group room: connected, never sent anything.
    @MainActor final class IdleSeat: NativeAgentTransport {
        var eventHandler: ((NativeAgentEvent) -> Void)?
        var identity: ProviderIdentity?
        func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { let id = ProviderIdentity(id: UUID().uuidString.lowercased(), started: false); self.identity = id; return id }
        func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("not used") }
        func stop() async throws {}
        func stopPrevious() async throws {}
        func close() {}
        func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("not used") }
    }
    /// Forwards to the real transport and measures at the hand-over point.
    @MainActor final class Measured: NativeAgentTransport {
        let inner: NativeGrokTransport
        var eventHandler: ((NativeAgentEvent) -> Void)?
        var handedOver: Date?, firstWord: Date?, finished: Date?, bytes = 0, mode = "full"
        var identity: ProviderIdentity? { inner.identity }
        var deliversCapabilities: Bool { inner.deliversCapabilities }
        var requiresFreshTurnContext: Bool { inner.requiresFreshTurnContext }
        init(_ inner: NativeGrokTransport) {
            self.inner = inner
            inner.eventHandler = { [weak self] event in
                guard let self else { return }
                if case .delta = event, self.firstWord == nil { self.firstWord = Date() }
                if case .replace = event, self.firstWord == nil { self.firstWord = Date() }
                if case .finished = event { self.finished = Date() }
                self.eventHandler?(event)
            }
        }
        func reset() { handedOver = nil; firstWord = nil; finished = nil; bytes = 0; mode = "full" }
        func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { try await inner.connect(identity, capabilities: capabilities) }
        func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
            if handedOver == nil { handedOver = Date() }
            // Exactly what 6008c72's transport sends: the Welcome Wagon around the room's text.
            bytes += GrokWelcomeWagon.packet(name: names["grok"] ?? "Grok", context: text, capabilities: capabilities).utf8.count + attachments.filter(\.isImage).reduce(0) { $0 + $1.byteCount }
            try await inner.send(text: text, requestID: requestID, attachments: attachments, capabilities: capabilities)
        }
        func stop() async throws { try await inner.stop() }
        func stopPrevious() async throws { try await inner.stopPrevious() }
        func close() { inner.close() }
        func connectionDetail() async throws -> ConnectionDetail { try await inner.connectionDetail() }
    }
    static func history(_ count: Int, size: Int, authors: [String]) -> [[String: String]] {
        (0..<count).map { index in
            let author = authors[index % authors.count]
            let body = "Synthetic \(author) message \(index) about the Silkwire greeting app, its build, the review notes and next steps. "
            return ["author": author, "text": String(String(repeating: body, count: max(1, size / body.count)).prefix(size)), "state": author == "Jason" ? "sent" : "completed"]
        }
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        guard ProcessInfo.processInfo.environment["SILKWIRE_LIVE_GROK"] == "1" else {
            print("SKIP GrokLiveTimingTests: set SILKWIRE_LIVE_GROK=1 to talk to the real signed-in Grok helper."); exit(77)
        }
        let version = ProcessInfo.processInfo.environment["GROK_TIMING_VERSION"] ?? "unknown"
        let work = try NativeTemporaryDirectory.createWorkspace()
        let old = GrokSeat.current, oldBrief = AgentBriefing.folderOverride
        defer { GrokSeat.activate(old); AgentBriefing.folderOverride = oldBrief }
        var grok = GrokTeammatePreferences(); grok.created = true; grok.name = "Grok"
        GrokSeat.activate(grok)
        AgentBriefing.folderOverride = work.appendingPathComponent("AboutYou")
        var samples: [Sample] = []
        for room in ["one-on-one", "group"] {
            let big = room == "group"
            var events: [[String: Any]] = []
            // The first reply text the room hands the screen for each request (what Jason sees).
            var seen: [String: Date] = [:]
            var measured: Measured?
            let nativeRoom = NativeRoom(emit: { value in
                events.append(value)
                if ["delta", "replace"].contains(value["type"] as? String ?? ""), let id = value["requestId"] as? String, seen[id] == nil,
                   !((value["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { seen[id] = Date() }
            }, factory: { agent, _ in
                if agent == "grok" { let m = Measured(NativeGrokTransport(configuration: .official)); measured = m; return m }
                return IdleSeat()
            })
            let projectID = UUID()
            if big {
                // A Workbench through the same service the app uses.
                let file = FeatureBoardFile(root: work.appendingPathComponent("Features-" + room), projectID: projectID)
                let workbenchRoom = UUID()
                let context = FeatureHostContext(participants: ["grok", "claude", "codex"], rooms: [workbenchRoom], discussionExists: { _ in false }, tasks: { _ in [] }, receipt: { _, _ in [:] }, review: { _, _ in [:] })
                let service = FeaturesService(file: file, context: { context })
                var revision = 0
                for index in 1...12 {
                    let item = FeatureItem(title: "Synthetic feature \(index): greeting app part \(index)", description: String(repeating: "Synthetic description of the part, its owner and its review state. ", count: 6), acceptanceCriteria: ["Synthetic acceptance \(index)a", "Synthetic acceptance \(index)b"], discussions: [], agentProposal: "Proposed by a teammate")
                    do { revision = try service.save(.init(expectedRevision: revision, item: item, reason: "synthetic"), actor: "claude", roomID: workbenchRoom).revision }
                    catch { print("Workbench item \(index) not saved: \(error.localizedDescription)"); break }
                }
                nativeRoom.featuresProvider = { $0 == projectID ? service : nil }
            }
            // NativeRoom allows a Project brief of up to 2,000 characters; the group room uses all of it.
            let brief = big ? String(String(repeating: "Synthetic Project brief: build and review the greeting app together, with owners, review rules and release steps. ", count: 30).prefix(2_000)) : "Synthetic one-on-one brief."
            await nativeRoom.dispatch(["action": "connect", "conversationID": UUID().uuidString, "projectID": projectID.uuidString, "participants": big ? ["grok", "claude", "codex"] : ["grok"], "projectBrief": brief])
            let connectEnd = Date().addingTimeInterval(30)
            while !events.contains(where: { $0["type"] as? String == "connection" && $0["agent"] as? String == "grok" && ["connected", "disconnected"].contains($0["state"] as? String ?? "") }), Date() < connectEnd { try await Task.sleep(for: .milliseconds(20)) }
            guard events.contains(where: { $0["type"] as? String == "connection" && $0["agent"] as? String == "grok" && $0["state"] as? String == "connected" }) else {
                print("Grok connection events: \(events.filter { $0["agent"] as? String == "grok" }.map { "\($0["state"] ?? "") \($0["message"] ?? "")" })")
                throw nativeFailure("Grok did not connect in the \(room) room")
            }
            // Room sizes: one-on-one = 12 short messages; group = 4,200 messages in the room,
            // the 200 most recent supplied (as the store does), ~1,400 characters each.
            var history = big ? history(200, size: 1_400, authors: ["Jason", "Claude", "Codex", "Grok"]) : history(12, size: 160, authors: ["Jason", "Grok"])
            var total = big ? 4_200 : 12
            let memory = big ? String(repeating: "Saved team note: keep greetings short; Claude owns the build; Codex reviews. ", count: 60) : ""
            let receipts: [[String: String]] = big ? (0..<8).map { _ in ["id": UUID().uuidString, "text": String(repeating: "Builder receipt: step passed with exit 0; files changed and checks recorded. ", count: 25), "state": "completed"] } : []
            for turn in 1...5 {
                measured?.reset()
                let request = UUID().uuidString
                let ask = "Turn \(turn) of a Silkwire timing check. In one short sentence, name one thing the room should do next for the greeting app."
                var message: [String: Any] = ["action": "send", "requestId": request, "text": ask, "targets": ["grok"], "history": history, "historyTotal": total]
                if big { message["projectMemory"] = String(memory.prefix(TeamMemory.deliveredLimit)); message["buildArtifacts"] = receipts }
                await nativeRoom.dispatch(message)
                let end = Date().addingTimeInterval(200)
                while !events.contains(where: { $0["type"] as? String == "settled" && $0["requestId"] as? String == request }) {
                    guard Date() < end else { throw nativeFailure("turn \(turn) timed out in the \(room) room") }
                    try await Task.sleep(for: .milliseconds(20))
                }
                let reply = events.last { $0["type"] as? String == "replace" && $0["requestId"] as? String == request }?["text"] as? String ?? ""
                let finished = events.last { $0["type"] as? String == "finished" && $0["requestId"] as? String == request }
                let context = events.last { $0["type"] as? String == "context" && $0["requestId"] as? String == request }
                guard let m = measured, let handed = m.handedOver else { throw nativeFailure("no hand-over recorded") }
                var mode = m.mode, detail = "status \(finished?["status"] as? String ?? "?")"
                // LIVE-ONLY BEGIN
                if let timing = m.inner.timings.last {
                    mode = timing.continuing ? "gap only" : "full catch-up"
                    func ms(_ date: Date?) -> String { date.map { String(format: "%.2f", $0.timeIntervalSince(timing.handedOver)) } ?? "-" }
                    detail += "; helper reused \(timing.reusedHelper), session reused \(timing.reusedSession), pid \(timing.pid); helper start \(ms(timing.helperStarted)) s, signed in \(ms(timing.signedIn)) s, session \(ms(timing.sessionReady)) s, prompt sent \(ms(timing.promptSent)) s"
                }
                // LIVE-ONLY END
                detail += "; room prompt \(context?["promptCharacters"] as? Int ?? -1) chars"
                let sample = Sample(room: room, turn: turn, bytes: m.bytes, firstWord: m.firstWord.map { $0.timeIntervalSince(handed) }, firstSeen: seen[request].map { $0.timeIntervalSince(handed) }, done: m.finished.map { $0.timeIntervalSince(handed) }, handover: handed.timeIntervalSince1970, mode: mode, reply: String(reply.prefix(160)), detail: detail)
                samples.append(sample)
                print("TIMING \(version) \(room) turn \(turn): \(sample.bytes) bytes, first word \(sample.firstWord.map { String(format: "%.2f s", $0) } ?? "none"), first SEEN \(sample.firstSeen.map { String(format: "%.2f s", $0) } ?? "none"), done \(sample.done.map { String(format: "%.2f s", $0) } ?? "none"), \(mode); \(detail); reply \(sample.reply.debugDescription)")
                // The room moves on: Jason's message, Grok's reply, and (group) two teammates.
                history.append(["author": "Jason", "text": ask, "state": "sent"]); total += 1
                if !reply.isEmpty { history.append(["author": names["grok"] ?? "Grok", "text": reply, "state": "completed"]); total += 1 }
                if big {
                    for author in ["Claude", "Codex"] {
                        history.append(["author": author, "text": "Synthetic \(author) follow-up after turn \(turn): " + String(repeating: "a short note on the build and review. ", count: 20), "state": "completed"]); total += 1
                    }
                }
                history = Array(history.suffix(200))
                try await Task.sleep(for: .seconds(2))
            }
            nativeRoom.close()
        }
        if let out = ProcessInfo.processInfo.environment["GROK_TIMING_JSON"] {
            try JSONEncoder().encode(samples).write(to: URL(fileURLWithPath: out))
        }
    }
}
// LIVE-ONLY BEGIN
/// On the live-session build, NativeRoom hands Grok the turn at prepareLiveSession.
extension GrokLiveTimingTests.Measured: GrokLiveSession {
    var liveSessionEpoch: String? { inner.liveSessionEpoch }
    func prepareLiveSession() async throws {
        if handedOver == nil { handedOver = Date() }
        try await inner.prepareLiveSession()
    }
    func sendLive(continuing: GrokTurnText?, epoch: String?, full: GrokTurnText, requestID: String, capabilities: String) async throws -> GrokSentTurn {
        let sent = try await inner.sendLive(continuing: continuing, epoch: epoch, full: full, requestID: requestID, capabilities: capabilities)
        bytes += sent.bytes; mode = sent.continuing ? "gap only" : "full catch-up"
        return sent
    }
}
// LIVE-ONLY END
