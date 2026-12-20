import Foundation
import Darwin

/// Runs unchanged against the base and candidate. Uses room-visible events, a private
/// synthetic library and a fixture with fixed 80 ms and 120 ms response delays.
@main struct GrokDeliveryTimingTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let root = try NativeTemporaryDirectory.createWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let savedSeat = GrokSeat.current
        var preferences = GrokTeammatePreferences(); preferences.created = true; preferences.name = "Grok"
        GrokSeat.activate(preferences)
        defer { GrokSeat.activate(savedSeat) }
        let savedBrief = AgentBriefing.folderOverride
        AgentBriefing.folderOverride = root.appendingPathComponent("AboutYou")
        defer { AgentBriefing.folderOverride = savedBrief }
        let path = root.appendingPathComponent("grok")
        let python = ProviderPaths.firstExecutable(["/opt/homebrew/bin/python3", "/usr/bin/python3"])!
        let script = try String(contentsOfFile: "Tests/Fixtures/grok_helper.py", encoding: .utf8)
        try script.replacingOccurrences(of: "#!PYTHON_FIXTURE", with: "#!" + python).write(to: path, atomically: true, encoding: .utf8)
        chmod(path.path, 0o700)
        try "benchmark".write(to: root.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        let config = try GrokHelperConfiguration.fixture(executable: path.path, root: root)
        var first: [String: Date] = [:], last: [String: Date] = [:]
        var connected = false
        let grok = NativeGrokTransport(configuration: config)
        let room = NativeRoom(emit: { event in
            if event["type"] as? String == "connection", event["state"] as? String == "connected" { connected = true }
            guard let key = event["requestId"] as? String else { return }
            if ["delta", "replace"].contains(event["type"] as? String ?? ""), !(event["text"] as? String ?? "").isEmpty, first[key] == nil { first[key] = Date() }
            if event["type"] as? String == "finished", event["status"] as? String == "completed" { last[key] = Date() }
        }, factory: { _, _ in grok })
        defer { room.close() }
        func wait(_ condition: () -> Bool) async throws {
            let until = Date().addingTimeInterval(15)
            while !condition() {
                guard Date() < until else { throw nativeFailure("Synthetic benchmark timed out") }
                try await Task.sleep(for: .milliseconds(4))
            }
        }
        let start = Date()
        await room.dispatch(["action":"connect","conversationID":UUID().uuidString,"projectID":UUID().uuidString,"participants":["grok"],"projectBrief":"Synthetic benchmark room"])
        try await wait { connected }
        print("connect_ms", Date().timeIntervalSince(start) * 1000)
        var history: [[String: String]] = []
        print("turn,first_visible_ms,full_reply_ms,text_bytes,reused_helper,reused_session")
        for turn in 1...10 {
            let key = UUID().uuidString, ask = "Synthetic timing turn " + String(turn)
            let began = Date()
            await room.dispatch(["action":"send","requestId":key,"text":ask,"targets":["grok"],"history":history,"historyTotal":history.count])
            try await wait { last[key] != nil }
            guard let seen = first[key], let finished = last[key], let timing = grok.timings.last, timing.requestID == key else { throw nativeFailure("Missing timing evidence") }
            print([String(turn),String(format:"%.2f",seen.timeIntervalSince(began)*1000),String(format:"%.2f",finished.timeIntervalSince(began)*1000),String(timing.bytesSent),String(timing.reusedHelper),String(timing.reusedSession)].joined(separator:","))
            history.append(["author":"Jason","text":ask,"state":"sent"])
            history.append(["author":"Grok","text":"Synthetic visible reply. Synthetic Grok reply 🕸️","state":"completed"])
        }
    }
}
