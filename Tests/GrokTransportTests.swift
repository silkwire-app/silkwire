import Foundation
import Darwin

@main struct GrokTransportTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let original = GrokSeat.current
        var preferences = GrokTeammatePreferences(); preferences.created = true
        GrokSeat.activate(preferences); defer { GrokSeat.activate(original) }
        var checks = 0
        func check(_ value: Bool, _ label: String) throws { guard value else { throw nativeFailure("FAIL " + label) }; checks += 1; print("PASS " + label) }
        func wait(_ label: String, _ condition: () -> Bool) async throws {
            let end = Date().addingTimeInterval(12)
            while !condition() { guard Date() < end else { throw nativeFailure("Timed out: " + label) }; try await Task.sleep(for: .milliseconds(10)) }
        }
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("GrokTransport-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let source = try String(contentsOfFile: "Tests/Fixtures/grok_helper.py", encoding: .utf8)
        let python = ProviderPaths.firstExecutable(["/opt/homebrew/bin/python3", "/usr/bin/python3"])!
        func fixture(_ mode: String) throws -> (URL, GrokHelperConfiguration) {
            let root = base.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try mode.write(to: root.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
            let helper = root.appendingPathComponent("grok")
            try source.replacingOccurrences(of: "#!PYTHON_FIXTURE", with: "#!" + python).write(to: helper, atomically: true, encoding: .utf8)
            chmod(helper.path, 0o700)
            return (root, try .fixture(executable: helper.path, root: root))
        }
        func records(_ root: URL) -> [[String: Any]] {
            ((try? String(contentsOf: root.appendingPathComponent("methods.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
        }
        func methods(_ root: URL) -> [String] { records(root).compactMap { $0["method"] as? String } }
        func finished(_ events: [NativeAgentEvent]) -> [String] { events.compactMap { if case .finished(let status, _) = $0 { return status }; return nil } }
        func deltas(_ events: [NativeAgentEvent]) -> String { events.compactMap { if case .delta(let text) = $0 { return text }; return nil }.joined() }
        do {
            let (root, config) = try fixture("fragmented")
            let transport = NativeGrokTransport(configuration: config)
            var events: [NativeAgentEvent] = [], pids: [Int32] = []
            transport.eventHandler = { events.append($0) }; transport.observedPID = { pids.append($0) }
            try check(methods(root).isEmpty, "construction performs no helper work")
            _ = try await transport.connectionDetail()
            try check(methods(root).isEmpty, "Connections status performs no helper/authentication work")
            let identity = try await transport.connect(nil, capabilities: "unused")
            try check(!methods(root).contains("session/new") && !methods(root).contains("session/prompt"), "Connect authenticates without session or inference")
            for turn in 1...2 {
                try await transport.send(text: "Current Project goal \(turn); current role and ownership", requestID: UUID().uuidString, attachments: [], capabilities: "READ_PROJECT granted; WORK_PROJECT absent; COMPUTER absent")
                try await wait("reply \(turn)") { finished(events).count == turn }
                try check(finished(events).last == "completed", "fragmented helper reply completes after physical EOF/drain")
            }
            let launches = records(root).filter { ["launch", "version"].contains($0["method"] as? String ?? "") }
            try check(launches.allSatisfy { record in
                let args = record["args"] as? [String] ?? []
                return args.contains("--no-auto-update") && !args.contains("--always-approve") && !args.contains("--yolo") && !args.contains("--model")
            }, "every helper launch disables updates and supplies no unrestricted approval or invented model")
            // Live session (6008c72: one helper and one session per turn).
            try check(pids.count == 1 && Set(records(root).filter { $0["method"] as? String == "prompt" }.compactMap { $0["pid"] as? Int }) == Set(pids.map(Int.init)), "both turns use the one live helper process started at Connect")
            try check(methods(root).filter { $0 == "session/new" }.count == 1, "the first send opens one ACP session; the second reuses it")
            try check(transport.identity?.id == identity.id, "logical teammate/conversation identity is stable")
            let prompts = try String(contentsOf: root.appendingPathComponent("prompts.jsonl"), encoding: .utf8)
            try check(prompts.contains("SILKWIRE WELCOME WAGON") && prompts.contains("WORK_PROJECT absent") && prompts.contains("Current Project goal"), "Welcome Wagon carries exact current context and grant snapshot")
            try check(deltas(events).contains("🕸️"), "fragmented UTF-8 is preserved through the real process pipes")
            transport.close()
            for pid in pids { try await wait("physical helper exit") { kill(pid, 0) != 0 && errno == ESRCH } }
        }
        do {
            let (root, config) = try fixture("boundary")
            let outside = base.appendingPathComponent("outside-canary")
            try "OUTSIDE_SYNTHETIC_CANARY".write(to: outside, atomically: true, encoding: .utf8)
            try outside.path.write(to: root.appendingPathComponent("outside-path"), atomically: true, encoding: .utf8)
            let listener = socket(AF_INET, SOCK_STREAM, 0); defer { Darwin.close(listener) }
            var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET); address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1")); address.sin_port = 0
            let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            guard bound == 0, listen(listener, 1) == 0 else { throw nativeFailure("Cannot prepare synthetic loopback listener") }
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &size) } }
            try String(UInt16(bigEndian: address.sin_port)).write(to: root.appendingPathComponent("network-port"), atomically: true, encoding: .utf8)
            let transport = NativeGrokTransport(configuration: config)
            var events: [NativeAgentEvent] = []; transport.eventHandler = { events.append($0) }
            _ = try await transport.connect(nil, capabilities: "")
            try await transport.send(text: "Synthetic boundary probe", requestID: UUID().uuidString, attachments: [], capabilities: "")
            try await wait("boundary reply") { !finished(events).isEmpty }
            let boundary = records(root).first { $0["method"] as? String == "boundary" }
            try check(finished(events) == ["completed"] && ["readBlocked", "writeBlocked", "childBlocked", "forkBlocked", "networkBlocked"].allSatisfy { boundary?[$0] as? Bool == true }, "kernel sandbox blocks outside fixture reads/writes, child reads and loopback networking")
            try check(try String(contentsOf: outside, encoding: .utf8) == "OUTSIDE_SYNTHETIC_CANARY" && FileManager.default.fileExists(atPath: root.path + "/workspace/private.txt"), "assigned private workspace remains writable while outside canary is intact")
            transport.close()
        }
        for mode in ["badversion", "badprotocol", "authfail", "apikey"] {
            let (root, config) = try fixture(mode); let transport = NativeGrokTransport(configuration: config)
            var rejected = false
            do { _ = try await transport.connect(nil, capabilities: "") } catch { rejected = true; try check(!error.localizedDescription.contains("SYNTHETIC_PRIVATE_AUTH_DIAGNOSTIC"), "auth diagnostics sanitized") }
            try check(rejected && !methods(root).contains("session/new") && !methods(root).contains("session/prompt"), mode + " cannot create a session/inference")
            transport.close()
        }
        do {
            let (_, config) = try fixture("good")
            try FileManager.default.moveItem(atPath: config.executable, toPath: config.executable + ".held")
            let transport = NativeGrokTransport(configuration: config)
            var rejected = false; do { _ = try await transport.connect(nil, capabilities: "") } catch { rejected = true }
            try check(rejected, "missing helper rejected without execution"); transport.close()
        }
        for mode in ["malformed", "oversized", "stderr", "eof", "runtime-tool", "hang", "closed", "drop-after-read", "rate-limit", "refusal", "partial-refusal", "progress-cap"] {
            let (root, config) = try fixture(mode)
            let transport = NativeGrokTransport(configuration: config, replyDeadline: ["hang", "progress-cap"].contains(mode) ? 0.25 : 5,
                                                maximumTurnDuration: mode == "progress-cap" ? .seconds(1) : NativeGrokTransport.maximumTurnDuration)
            var events: [NativeAgentEvent] = []; var pid: Int32?
            transport.eventHandler = { events.append($0) }; transport.observedPID = { pid = $0 }
            _ = try await transport.connect(nil, capabilities: "")
            try await transport.send(text: "Synthetic bounded reply", requestID: UUID().uuidString, attachments: [], capabilities: "")
            try await wait(mode + " fails") { !finished(events).isEmpty }
            // grok-stay-connected: a tool Grok starts on his own is stopped by Silkwire (a definite
            // failure that names it); it is not a lost connection.
            let definite = ["refusal", "rate-limit", "runtime-tool"].contains(mode)
            try check(finished(events) == [definite ? "failed" : "unconfirmed"], mode + " records the delivery outcome")
            let detail = events.compactMap { if case .finished(_, let why) = $0 { return why }; return nil }.last ?? ""
            let expected = ["malformed": "malformed reply", "runtime-tool": "without Silkwire's approval, so Silkwire stopped this reply", "hang": "timed out", "eof": "Partial output received", "closed": "connection closed", "drop-after-read": "Exit status 9", "refusal": "refused", "partial-refusal": "Partial output received", "rate-limit": "rate limit", "progress-cap": "maximum turn duration reached"]
            if let reason = expected[mode] { try check(detail.contains(reason), mode + " reports " + reason + ": " + detail) }
            try check(definite || detail.contains("Delivery uncertain"), mode + " preserves delivery uncertainty")
            try check(methods(root).filter { $0 == "session/prompt" }.count == 1, mode + " transmitted exactly one prompt")
            if ["refusal", "rate-limit", "partial-refusal"].contains(mode) {
                try check(transport.livePID == pid && !transport.requiresReconnect, mode + " keeps the provider session available")
            } else {
                if let pid { try await wait(mode + " physical exit") { kill(pid, 0) != 0 && errno == ESRCH } }
                let staysConnected = ["hang", "progress-cap", "runtime-tool"].contains(mode)
                try check(transport.requiresReconnect != staysConnected, mode + " separates timer expiry and Silkwire's own tool stop from a closed connection")
            }
            transport.close()
        }
        do {
            let (root, config) = try fixture("valid-stdout-burst")
            let transport = NativeGrokTransport(configuration: config)
            var events: [NativeAgentEvent] = []
            transport.eventHandler = { events.append($0) }
            _ = try await transport.connect(nil, capabilities: "")
            try await transport.send(text: "Synthetic burst", requestID: UUID().uuidString, attachments: [], capabilities: "")
            // Hold the main actor until the child has flushed all three frames. The stdout
            // decoder must drain the pipe even while room rendering is unavailable.
            let until = Date().addingTimeInterval(3)
            while !methods(root).contains("burst-drained"), Date() < until { usleep(5_000) }
            try await wait("bounded stdout burst") { !finished(events).isEmpty }
            try check(methods(root).contains("burst-drained") && finished(events) == ["completed"] &&
                      deltas(events) == "Synthetic Grok reply 🕸️" && methods(root).filter { $0 == "session/prompt" }.count == 1,
                      "valid-stdout-burst: legal frames drain under backpressure and deliver one reply")
            transport.close()
        }
        // Exercise both clocks at the actual transport boundary, with a private helper per case.
        for mode in ["progress-then-heartbeats", "checkpoint-replay", "steady-complete", "steady-ceiling"] {
            let (root, config) = try fixture(mode)
            let idle = 0.36
            let ceiling = mode == "steady-complete" || mode == "progress-then-heartbeats" ? 2.8 : 1.25
            let transport = NativeGrokTransport(configuration: config, replyDeadline: idle, maximumTurnDuration: .seconds(ceiling))
            _ = try await transport.connect(nil, capabilities: "")
            try await transport.prepareLiveSession()
            let began = ContinuousClock.now
            var visible = "", reason = "", statuses: [String] = []
            var lastText = began, ended = began
            transport.eventHandler = { event in
                switch event {
                case .delta(let text): visible += text; lastText = .now
                case .replace(let text): visible = text; lastText = .now
                case .finished(let status, let message):
                    ended = .now; statuses.append(status); reason = message ?? ""
                default: break
                }
            }
            _ = try await transport.sendLive(continuing: nil, epoch: nil, full: .init(text: "Check the timer", attachments: []),
                                             requestID: UUID().uuidString, capabilities: "")
            try await wait(mode) { !statuses.isEmpty }
            let elapsed = began.duration(to: ended), sinceText = lastText.duration(to: ended)
            print("TIMING", mode, "dispatch to terminal", elapsed, "last visible update to terminal", sinceText)
            try check(methods(root).filter { $0 == "session/prompt" }.count == 1, mode + " submitted once")
            switch mode {
            case "progress-then-heartbeats":
                try check(statuses == ["unconfirmed"] && reason.contains("timed out waiting for progress"), "heartbeats after real progress end with idle timeout")
                try check(visible == "sample 0; sample 1; sample 2; sample 3; " && methods(root).filter { $0 == "heartbeat" }.count >= 3, "partial reply preserved while bare heartbeats continue")
                try check(sinceText >= .seconds(idle - 0.06) && sinceText < .seconds(idle + 0.22) && elapsed > .seconds(idle * 1.7), "idle timeout measured from the last real update")
            case "steady-complete":
                let expected = (0..<18).map { "reading " + String($0) + "; " }.joined() + "Synthetic Grok reply 🕸️"
                try check(statuses == ["completed"] && visible == expected && elapsed > .seconds(3 * idle), "steady real progress delivers the full reply past three idle windows")
            default:
                try check(statuses == ["unconfirmed"] && reason.contains("maximum turn duration reached") && reason.contains("Partial output received") && reason.contains("Nothing was resent"), mode + " ceiling preserves partial output and does not retry")
                try check(elapsed >= .seconds(ceiling - 0.05) && elapsed < .seconds(ceiling + 0.28), mode + " ends at the absolute turn deadline")
                if mode == "checkpoint-replay" {
                    try check(visible == "Checkpoint trace prefix. " && methods(root).filter { $0 == "checkpoint" }.count > 10 && sinceText > .seconds(2 * idle), "identical synthetic checkpoints keep turn active until ceiling")
                } else {
                    try check(visible.hasPrefix("reading 0; reading 1; ") && visible.contains("reading 9; ") && sinceText < .seconds(idle), "ceiling preserves streamed readings while genuine progress is still arriving")
                }
            }
            transport.close()
        }
        // A host continuation uses the same room request ID. Starting another ACP prompt
        // for it cannot buy more time, while the next user turn gets its own deadline.
        do {
            let (root, config) = try fixture("normal")
            let transport = NativeGrokTransport(configuration: config, maximumTurnDuration: .milliseconds(400))
            var events: [NativeAgentEvent] = []; transport.eventHandler = { events.append($0) }
            _ = try await transport.connect(nil, capabilities: "")
            let id = UUID().uuidString
            try await transport.send(text: "First dispatch", requestID: id, attachments: [], capabilities: "")
            try await wait("first dispatch") { finished(events) == ["completed"] }
            try await Task.sleep(for: .milliseconds(500))
            var reason = ""
            do { try await transport.send(text: "Same turn", requestID: id, attachments: [], capabilities: "") } catch { reason = error.localizedDescription }
            try check(reason.contains("maximum turn duration reached") && methods(root).filter { $0 == "session/prompt" }.count == 1, "expired host continuation cannot restart the turn clock or submit")
            try await transport.send(text: "New turn", requestID: UUID().uuidString, attachments: [], capabilities: "")
            try await wait("new turn gets a new clock") { finished(events) == ["completed", "completed"] }
            transport.close()
        }
        // The second image prompt fits on a fresh helper. Crossing only the
        // cumulative pipe budget must rotate before its first byte is written.
        do {
            let (root, config) = try fixture("good")
            let transport = NativeGrokTransport(configuration: config)
            var events: [NativeAgentEvent] = []; transport.eventHandler = { events.append($0) }
            _ = try await transport.connect(nil, capabilities: "")
            for (index, size) in [1_250_000, 2_090_000].enumerated() {
                let image = Attachment(name: "synthetic.png", mimeType: "image/png", data: Data(repeating: 7, count: size))
                try await transport.send(text: "Synthetic image", requestID: UUID().uuidString, attachments: [image], capabilities: "")
                try await wait("image received") { finished(events).count == index + 1 }
            }
            try check(finished(events) == ["completed", "completed"] && methods(root).filter { $0 == "session/prompt" }.count == 2 && methods(root).filter { $0 == "session/resume" }.count == 1, "write-budget rotation submits each large image exactly once")
            transport.close()
        }
        // Kill the prepared process before sendLive. The only retry must choose the
        // full packet when the replacement helper cannot resume the previous session.
        do {
            let (root, config) = try fixture("good")
            let transport = NativeGrokTransport(configuration: config)
            var events: [NativeAgentEvent] = []; transport.eventHandler = { events.append($0) }
            _ = try await transport.connect(nil, capabilities: "")
            try await transport.prepareLiveSession()
            let oldEpoch = transport.liveSessionEpoch, pid = transport.livePID!
            try "resumegone".write(to: root.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
            kill(pid, SIGKILL)
            try await wait("prepared helper gone") { transport.livePID == nil }
            let result = try await transport.sendLive(continuing: .init(text: "GAP ONLY", attachments: []), epoch: oldEpoch,
                full: .init(text: "FULL ROOM CATCHUP", attachments: []), requestID: UUID().uuidString, capabilities: "")
            try await wait("pre-write race recovered") { finished(events) == ["completed"] }
            try check(!result.continuing && result.epoch != oldEpoch && methods(root).filter { $0 == "session/prompt" }.count == 1, "pre-write reconnect sends exactly once using replacement epoch")
            let saved = try String(contentsOf: root.appendingPathComponent("prompts.jsonl"), encoding: .utf8)
            try check(saved.contains("FULL ROOM CATCHUP") && !saved.contains("GAP ONLY"), "pre-write reconnect preserves room history")
            transport.close()
        }
        for mode in ["drop-before-once", "drop-before-always", "progress"] {
            let (root, config) = try fixture(mode)
            let transport = NativeGrokTransport(configuration: config, replyDeadline: mode == "progress" ? 0.25 : 5)
            var events: [NativeAgentEvent] = []; transport.eventHandler = { events.append($0) }
            _ = try await transport.connect(nil, capabilities: "")
            var threw = false
            do { try await transport.send(text: "One synthetic turn", requestID: UUID().uuidString, attachments: [], capabilities: "") } catch { threw = true }
            if mode == "drop-before-always" {
                try check(threw && methods(root).filter { $0 == "session/new" }.count == 2 && !methods(root).contains("session/prompt"), "definite non-delivery exhausts exactly one retry")
            } else {
                try await wait(mode) { !finished(events).isEmpty }
                try check(finished(events) == ["completed"] && methods(root).filter { $0 == "session/prompt" }.count == 1, mode + " completes once")
                if mode == "drop-before-once" { try check(methods(root).filter { $0 == "session/new" }.count == 2, "one recovery before prompt submission") }
                else { try check(!deltas(events).contains("synthetic progress"), "non-visible progress renews the idle deadline") }
            }
            transport.close()
        }
        do {
            // Live session: text from a prompt that already finished arrives between turns.
            // 6008c72's single-prompt owner failed that reply at EOF; a live session cannot
            // take back an accepted reply, so the seat disconnects visibly and nothing is resent.
            let (_, config) = try fixture("latebetween"); let transport = NativeGrokTransport(configuration: config)
            var events: [NativeAgentEvent] = []; var pid: Int32?
            transport.eventHandler = { events.append($0) }; transport.observedPID = { pid = $0 }
            _ = try await transport.connect(nil, capabilities: "")
            try await transport.send(text: "Synthetic bounded reply", requestID: UUID().uuidString, attachments: [], capabilities: "")
            try await wait("late text disconnects") { events.contains { if case .disconnected = $0 { return true }; return false } }
            try check(!deltas(events).contains("LATE TEXT"), "late text from a finished prompt is never shown as reply text")
            if let pid { try await wait("late helper physical exit") { kill(pid, 0) != 0 && errno == ESRCH } }
            var needsReconnect = false
            do { try await transport.send(text: "not replayed", requestID: UUID().uuidString, attachments: [], capabilities: "") } catch { needsReconnect = true }
            try check(needsReconnect, "late text between turns requires explicit reconnect; no automatic resend")
            transport.close()
        }
        do {
            let (root, config) = try fixture("denied"); let transport = NativeGrokTransport(configuration: config)
            var events: [NativeAgentEvent] = []; transport.eventHandler = { events.append($0) }
            _ = try await transport.connect(nil, capabilities: "")
            try await transport.send(text: "Deny built-in requests", requestID: UUID().uuidString, attachments: [], capabilities: "")
            try await wait("denials") { !finished(events).isEmpty }
            try check(records(root).filter { ["permission-denied", "terminal-denied"].contains($0["method"] as? String ?? "") }.allSatisfy { $0["correct"] as? Bool == true } && finished(events) == ["completed"], "ACP permission and terminal requests are denied without host execution")
            transport.close()
        }
        do {
            let (root, config) = try fixture("hang"); let transport = NativeGrokTransport(configuration: config)
            var events: [NativeAgentEvent] = [], pid: Int32?
            transport.eventHandler = { events.append($0) }; transport.observedPID = { pid = $0 }
            let identity = try await transport.connect(nil, capabilities: "")
            try await transport.send(text: "cancel", requestID: UUID().uuidString, attachments: [], capabilities: "")
            try await wait("prompt entered") { methods(root).contains("session/prompt") }
            try await transport.stop()
            try check(finished(events) == ["interrupted"], "Stop emits one interrupted outcome after owned helper exit")
            if let pid { try check(kill(pid, 0) != 0 && errno == ESRCH, "Stop confirms physical termination") }
            transport.close()
            try "good".write(to: root.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
            _ = try await transport.connect(identity, capabilities: "")
            let promptCount = methods(root).filter { $0 == "session/prompt" }.count
            try check(promptCount == 1 && transport.identity?.id == identity.id, "Reconnect preserves identity and does not replay cancellation")
            try await transport.send(text: "explicit Retry", requestID: UUID().uuidString, attachments: [], capabilities: "")
            try await wait("Retry reply") { finished(events).count == 2 }
            try check(finished(events).last == "completed", "explicit Retry succeeds with a new helper")
            transport.close()
        }
        do {
            let (root, config) = try fixture("retired"); let transport = NativeGrokTransport(configuration: config)
            var events: [NativeAgentEvent] = []; transport.eventHandler = { events.append($0) }
            let saved = try await transport.connect(nil, capabilities: "")
            try await transport.send(text: "old run", requestID: UUID().uuidString, attachments: [], capabilities: "")
            try await wait("retired prompt started") { methods(root).contains("session/prompt") }
            transport.close()
            try "good".write(to: root.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
            _ = try await transport.connect(saved, capabilities: "")
            try await transport.send(text: "new run", requestID: UUID().uuidString, attachments: [], capabilities: "")
            try await wait("fresh reply") { finished(events).contains("completed") }
            try await Task.sleep(for: .milliseconds(500))
            try check(!deltas(events).contains("RETIRED PROCESS TEXT") && finished(events) == ["completed"], "retired-process events cannot enter replacement run with the same ACP session ID")
            transport.close()
        }
        do {
            let (root, config) = try fixture("authhang")
            let model = GrokConnectionSetup(configuration: config)
            model.connect()
            try await wait("authentication waiting") { methods(root).contains("authenticate") }
            model.cancel(); try await Task.sleep(for: .milliseconds(300))
            try check(model.state == .cancelled && !methods(root).contains("session/new") && !methods(root).contains("session/prompt"), "cancelling Connect fences late authentication and creates no session/prompt")
        }
        for (mode, expected) in [("good", "completed"), ("noimage", "failed")] {
            let (root, config) = try fixture(mode); let transport = NativeGrokTransport(configuration: config)
            var events: [NativeAgentEvent] = []; transport.eventHandler = { events.append($0) }
            _ = try await transport.connect(nil, capabilities: "")
            let image = Attachment(name: "synthetic.png", mimeType: "image/png", data: Data([137,80,78,71]))
            if mode == "noimage" {
                do {
                    try await transport.send(text: "Unsupported image", requestID: UUID().uuidString, attachments: [image], capabilities: "")
                    throw nativeFailure("unsupported image was accepted")
                } catch { try check(isNativeInputRefusal(error) && !methods(root).contains("session/prompt"), "unsupported image refused before submission") }
                transport.close(); continue
            }
            try await transport.send(text: "Synthetic image capability negotiation", requestID: UUID().uuidString, attachments: [image], capabilities: "")
            try await wait("image capability") { !finished(events).isEmpty }
            try check(finished(events) == [expected], "image input is conditional on this process's advertised ACP support")
            let imageRecord = records(root).first { $0["method"] as? String == "images" }
            try check(mode == "good" ? imageRecord?["valid"] as? Bool == true : !methods(root).contains("session/prompt"), "unsupported image input is never silently sent or discarded")
            transport.close()
        }
        let setupFixture = try fixture("good")
        let setup = GrokConnectionSetup(configuration: setupFixture.1)
        setup.connect(); try await wait("setup connection") { setup.state != .checking }
        try check(setup.state == .connected && !methods(setupFixture.0).contains("session/new"), "explicit Connections setup has a complete authentication-only fixture path")
        setup.cancel()
        for (mode, expected) in [("badversion", GrokSetupState.unsupportedHelper), ("authfail", .signInRequired)] {
            let f = try fixture(mode); let model = GrokConnectionSetup(configuration: f.1)
            model.connect(); try await wait("specific setup failure") { model.state != .checking }
            try check(model.state == expected, "setup distinguishes unsupported helper from rejected authentication")
            model.cancel()
        }
        print("PASS: \(checks) Grok managed process checks; synthetic fixtures: \(base.path)")
    }
}
