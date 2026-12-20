import Foundation
import AppKit
import CoreGraphics

/// LIVE, opt-in only (SILKWIRE_LIVE_GROK=1): focused-update-1, part 2. Grok's reply time on a
/// short, text-only message in a large SYNTHETIC room set up like Jason's Staging room (a granted
/// source folder with trusted Staging, computer control on with a synthetic screen that is never
/// used, Alexandria, a Workbench-free 4,200-message room with the latest 200 supplied). The real
/// signed-in Grok helper, through NativeRoom's real packet path; the other teammates are idle
/// stand-ins. Three turns. The same file runs on ffecc9c and on this branch.
@main struct SlimBriefGrokTimingTests {
    struct Sample: Codable { var turn: Int; var bytes: Int; var capabilities: Int; var firstWord: Double?; var done: Double?; var mode: String; var reply: String }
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
        var handedOver: Date?, firstWord: Date?, finished: Date?, bytes = 0, mode = "full", capabilityChars = 0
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
        func reset() { handedOver = nil; firstWord = nil; finished = nil; bytes = 0; mode = "full"; capabilityChars = 0 }
        func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { try await inner.connect(identity, capabilities: capabilities) }
        func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
            if handedOver == nil { handedOver = Date() }
            // Exactly what 6008c72's transport sends: the Welcome Wagon around the room's text.
            capabilityChars = capabilities.utf16.count
            bytes += GrokWelcomeWagon.packet(name: names["grok"] ?? "Grok", context: text, capabilities: capabilities).utf8.count + attachments.filter(\.isImage).reduce(0) { $0 + $1.byteCount }
            try await inner.send(text: text, requestID: requestID, attachments: attachments, capabilities: capabilities)
        }
        func stop() async throws { try await inner.stop() }
        func stopPrevious() async throws { try await inner.stopPrevious() }
        func close() { inner.close() }
        func connectionDetail() async throws -> ConnectionDetail { try await inner.connectionDetail() }
    }
    @MainActor final class Screen: ComputerDriving {
        var backendName = "synthetic"
        var lastSyntheticEvent = Date.distantPast
        func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "TextEdit", bundleID: nil, windowTitle: nil) }
        func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { throw nativeFailure("not used") }
        func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { throw nativeFailure("not used") }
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
            print("SKIP SlimBriefGrokTimingTests: set SILKWIRE_LIVE_GROK=1 to talk to the real signed-in Grok helper."); exit(77)
        }
        let version = ProcessInfo.processInfo.environment["GROK_TIMING_VERSION"] ?? "unknown"
        let work = try NativeTemporaryDirectory.createWorkspace()
        let old = GrokSeat.current, oldBrief = AgentBriefing.folderOverride
        defer { GrokSeat.activate(old); AgentBriefing.folderOverride = oldBrief }
        var grok = GrokTeammatePreferences(); grok.created = true; grok.name = "Grok"
        GrokSeat.activate(grok)
        AgentBriefing.folderOverride = work.appendingPathComponent("AboutYou")
        let stage = WorkspaceEnvironment(staging: true, library: work.appendingPathComponent("Staging"))
        let source = stage.sources.appendingPathComponent("silkwire")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try "synthetic".write(to: source.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let projectID = UUID()
        var pages: [LibraryPage] = []
        _ = Alexandria.save(&pages, id: UUID(), section: "shared", title: "Decisions", body: "Decision: the Staging dock stays TEAL.", author: "Jason", baseRevision: nil)
        var events: [[String: Any]] = []
        var measured: Measured?
        let center = ComputerControlCenter(root: work.appendingPathComponent("Computer Control"), driver: Screen(), live: false, initialIdle: 3600)
        let nativeRoom = NativeRoom(emit: { events.append($0) }, factory: { agent, _ in
            if agent == "grok" { let m = Measured(NativeGrokTransport(configuration: .official)); measured = m; return m }
            return IdleSeat()
        }, trustedStorage: stage.library.appendingPathComponent("Team Workspaces"), trustedSandbox: stage, computer: center)
        nativeRoom.libraryProvider = { $0 == projectID ? pages : nil }
        nativeRoom.roomHistoryProvider = { _ in nil }
        nativeRoom.memoryReplacer = { _, _, _ in [:] }
        let brief = String(String(repeating: "Synthetic Project brief: build and review the greeting app together, with owners, review rules and release steps. ", count: 30).prefix(2_000))
        await nativeRoom.dispatch(["action": "connect", "conversationID": UUID().uuidString, "projectID": projectID.uuidString, "participants": ["grok", "claude", "codex"], "projectBrief": brief,
                                   "projectFolders": [["id": "silkwire", "name": "Silkwire source", "root": source.path]], "trustedFolderIDs": ["silkwire"]])
        let connectEnd = Date().addingTimeInterval(30)
        while !events.contains(where: { $0["type"] as? String == "connection" && $0["agent"] as? String == "grok" && ["connected", "disconnected"].contains($0["state"] as? String ?? "") }), Date() < connectEnd { try await Task.sleep(for: .milliseconds(20)) }
        guard events.contains(where: { $0["type"] as? String == "connection" && $0["agent"] as? String == "grok" && $0["state"] as? String == "connected" }) else {
            print("Grok connection events: \(events.filter { $0["agent"] as? String == "grok" }.map { "\($0["state"] ?? "") \($0["message"] ?? "")" })")
            throw nativeFailure("Grok did not connect")
        }
        var history = history(200, size: 1_400, authors: ["Jason", "Claude", "Codex", "Grok"])
        var total = 4_200
        let memory = String(String(repeating: "Saved team note: keep greetings short; Claude owns the build; Codex reviews. ", count: 60).prefix(TeamMemory.deliveredLimit))
        var samples: [Sample] = []
        for turn in 1...3 {
            measured?.reset()
            let request = UUID().uuidString
            let ask = "Thanks, that works. (Short timing check \(turn) of 3: reply with one short sentence.)"
            await nativeRoom.dispatch(["action": "send", "requestId": request, "text": ask, "targets": ["grok"], "history": history, "historyTotal": total, "projectMemory": memory])
            let end = Date().addingTimeInterval(200)
            while !events.contains(where: { $0["type"] as? String == "settled" && $0["requestId"] as? String == request }) {
                guard Date() < end else { throw nativeFailure("turn \(turn) timed out") }
                try await Task.sleep(for: .milliseconds(20))
            }
            let reply = events.last { $0["type"] as? String == "replace" && $0["requestId"] as? String == request }?["text"] as? String ?? ""
            let status = events.last { $0["type"] as? String == "finished" && $0["requestId"] as? String == request }?["status"] as? String ?? "?"
            guard let m = measured, let handed = m.handedOver else { throw nativeFailure("no hand-over recorded") }
            let sample = Sample(turn: turn, bytes: m.bytes, capabilities: m.capabilityChars, firstWord: m.firstWord.map { $0.timeIntervalSince(handed) }, done: m.finished.map { $0.timeIntervalSince(handed) }, mode: m.mode, reply: String(reply.prefix(160)))
            samples.append(sample)
            print("TIMING \(version) turn \(turn): \(sample.bytes) bytes sent, capability snapshot \(sample.capabilities) chars, first word \(sample.firstWord.map { String(format: "%.2f s", $0) } ?? "none"), done \(sample.done.map { String(format: "%.2f s", $0) } ?? "none"), \(sample.mode), status \(status); reply \(sample.reply.debugDescription)")
            history.append(["author": "Jason", "text": ask, "state": "sent"]); total += 1
            if !reply.isEmpty { history.append(["author": "Grok", "text": reply, "state": "completed"]); total += 1 }
            history = Array(history.suffix(200))
            try await Task.sleep(for: .seconds(2))
        }
        nativeRoom.close()
        if let out = ProcessInfo.processInfo.environment["GROK_TIMING_JSON"] { try JSONEncoder().encode(samples).write(to: URL(fileURLWithPath: out)) }
    }
}
/// On the live-session build, NativeRoom hands Grok the turn at prepareLiveSession.
extension SlimBriefGrokTimingTests.Measured: GrokLiveSession {
    var liveSessionEpoch: String? { inner.liveSessionEpoch }
    func prepareLiveSession() async throws {
        if handedOver == nil { handedOver = Date() }
        try await inner.prepareLiveSession()
    }
    func sendLive(continuing: GrokTurnText?, epoch: String?, full: GrokTurnText, requestID: String, capabilities: String) async throws -> GrokSentTurn {
        capabilityChars = capabilities.utf16.count
        let sent = try await inner.sendLive(continuing: continuing, epoch: epoch, full: full, requestID: requestID, capabilities: capabilities)
        bytes += sent.bytes; mode = sent.continuing ? "gap only" : "full catch-up"
        return sent
    }
}
