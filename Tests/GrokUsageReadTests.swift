import Foundation
import AppKit
import Darwin

/// Sidebar + Usage 1 (Dec 2): Grok's plan usage read with Grok Build's own usage request,
/// against the scripted helper (Tests/Fixtures/grok_helper.py). No provider, sign-in or network:
/// the helper is a synthetic ACP peer in a fixture folder, under its own sandbox-exec profile, so
/// this suite runs with the normal runner (the sealed launcher refuses a nested sandbox).
///
/// grok-parity-1 (Dec 5): the request is "_x.ai/billing" (leading underscore). This suite and the
/// fixture spell it out themselves; neither reads GrokPlanUsage.billingMethod, so a typo in the app
/// can't be matched by the same typo here. The fixture answers "x.ai/billing" Method not found.
///
/// Proves: the usage read connects (initialize, authenticate), asks _x.ai/billing, and exits, with no
/// session/new and no session/prompt; each kind of answer lands as the corner expects; a room's live
/// Grok session is never touched by it; and the store's refresh fills the SpaceXSI row.
@main struct GrokUsageReadTests {
    @MainActor static func preflight(_ suite: String, folder: URL) async {
        print(suite + " test folder (must be writable): " + folder.path)
        guard NativeSandboxState.isSandboxed else { return }
        let probe = try? await NativeProcess.run(executable: "/usr/bin/sandbox-exec", arguments: ["-p", "(version 1)(allow default)(deny network*)", "/usr/bin/true"], directory: folder, environment: ["PATH": "/usr/bin:/bin"], timeoutSeconds: 5, outputLimit: 4096, boundedIO: true)
        guard probe?.exitCode != 0 else { return }
        print("SKIP " + suite + ": this process is inside a command sandbox, and macOS refused the nested sandbox Grok's helper must run in. Run it with swift Scripts/test.swift outside the sealed launcher.")
        exit(77)
    }
    struct Record: Decodable { let method: String; let pid: Int32? }

    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let old = GrokSeat.current, oldBrief = AgentBriefing.folderOverride
        defer { GrokSeat.activate(old); AgentBriefing.folderOverride = oldBrief }
        let root = try NativeTemporaryDirectory.createWorkspace()
        await preflight("GrokUsageReadTests", folder: root)
        AgentBriefing.folderOverride = root.appendingPathComponent("AboutYou")
        var checks = 0, failures: [String] = []
        func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures.append(label); print("FAIL " + label) } }
        let python = ProviderPaths.firstExecutable(["/opt/homebrew/bin/python3", "/usr/bin/python3"])!
        let source = try String(contentsOfFile: "Tests/Fixtures/grok_helper.py", encoding: .utf8).replacingOccurrences(of: "#!PYTHON_FIXTURE", with: "#!" + python)

        /// A fresh peer folder with the given mode; returns the helper's configuration and its records.
        func peer(_ name: String, mode: String, billing: [String: Any]? = nil) throws -> (GrokHelperConfiguration, () -> [Record], URL) {
            let folder = root.appendingPathComponent("peer-" + name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let helper = folder.appendingPathComponent("grok")
            try source.write(to: helper, atomically: true, encoding: .utf8); chmod(helper.path, 0o700)
            try mode.write(to: folder.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
            if let billing { try JSONSerialization.data(withJSONObject: billing).write(to: folder.appendingPathComponent("billing.json")) }
            let config = try GrokHelperConfiguration.fixture(executable: helper.path, root: folder)
            let records = { () -> [Record] in
                ((try? String(contentsOf: folder.appendingPathComponent("methods.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n")
                    .compactMap { try? JSONDecoder().decode(Record.self, from: Data($0.utf8)) }
            }
            return (config, records, folder)
        }
        func gone(_ pid: Int32?) async -> Bool {
            guard let pid else { return false }
            for _ in 0..<200 { if kill(pid, 0) != 0 && errno == ESRCH { return true }; try? await Task.sleep(for: .milliseconds(10)) }
            return false
        }

        let usageMethod = "_x.ai/billing", oldName = "x.ai/billing"

        // MARK: 0. The fixture itself refuses the old name (raw ACP, no Silkwire code)
        print("== 0. The fixture: _x.ai/billing answered, x.ai/billing Method not found")
        do {
            let (_, _, folder) = try peer("raw", mode: "billing")
            let job = Process(); job.executableURL = folder.appendingPathComponent("grok"); job.arguments = ["agent", "stdio"]
            job.environment = ["GROK_HOME": folder.appendingPathComponent("home/.grok").path, "PATH": "/usr/bin:/bin"]
            let input = Pipe(), output = Pipe(); job.standardInput = input; job.standardOutput = output; job.standardError = FileHandle.nullDevice
            try job.run()
            let lines = [["jsonrpc": "2.0", "id": "a", "method": "initialize", "params": ["protocolVersion": 1]],
                         ["jsonrpc": "2.0", "id": "b", "method": oldName, "params": [String: Any]()],
                         ["jsonrpc": "2.0", "id": "c", "method": usageMethod, "params": [String: Any]()]] as [[String: Any]]
            for line in lines { input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: line) + Data("\n".utf8)) }
            try input.fileHandleForWriting.close()
            let replies = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n")
                .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            job.waitUntilExit()
            let old = replies.first { $0["id"] as? String == "b" }, new = replies.first { $0["id"] as? String == "c" }
            check((old?["error"] as? [String: Any])?["code"] as? Int == -32601, "the fixture answers the old name \"x.ai/billing\" -32601 Method not found")
            let config = (new?["result"] as? [String: Any])?["config"] as? [String: Any]
            check(config?["creditUsagePercent"] as? Double == 23.5 && (config?["currentPeriod"] as? [String: Any])?["type"] as? String == "USAGE_PERIOD_TYPE_WEEKLY"
                  && config?["billingPeriodEnd"] as? String == "2026-12-11T01:37:16.965+00:00", "and answers \"_x.ai/billing\" in grok 1.0.104's shape")
        }
        check(GrokPlanUsage.billingMethod == "_x.ai/billing", "the app asks \"_x.ai/billing\" (spelled out here, not read from the app)")

        // MARK: 1. The usage read: connect, ask _x.ai/billing, exit
        print("== 1. _x.ai/billing answered")
        do {
            let (config, records, _) = try peer("billing", mode: "billing")
            let before = Date()
            let detail = try await NativeGrokTransport(configuration: config).usageDetail()
            let methods = records().map(\.method)
            print("helper methods: \(methods)")
            check(detail.connectorStatus == .confirmed && detail.account == "Signed in", "the helper connected with its cached sign-in: confirmed")
            let end = 1_796_953_036.965   // 2026-12-11T01:37:16.965+00:00, currentPeriod.end
            check(detail.usage.count == 1 && detail.usage.first?.label == "Weekly" && detail.usage.first?.remainingPercent == 76.5
                  && abs((detail.usage.first?.resetsAt ?? 0) - end) < 0.01, "23.5% used in a USAGE_PERIOD_TYPE_WEEKLY period arrives as Weekly, 76.5% left, resetting at currentPeriod.end (\(detail.usage))")
            check((detail.usageReadAt ?? .distantPast) >= before && detail.note == GrokPlanUsage.billingNote, "the reading is dated when Grok answered")
            check(methods.contains("initialize") && methods.contains("authenticate") && methods.contains(usageMethod) && !methods.contains(oldName), "it sent initialize, authenticate and _x.ai/billing, never the old name")
            check(!methods.contains("session/new") && !methods.contains("session/prompt") && !methods.contains("session/resume"), "no session was opened and no prompt was sent")
            check(await gone(records().first { $0.method == "launch" }?.pid), "the helper exited after the read")
            var book = UsageBook(); book.absorb(detail, at: Date(), refresh: true)
            let row = UsageRow.rows(book, name: { $0 == "grok" ? "Grok" : $0 }, now: Date(timeIntervalSince1970: end - 3 * 86_400)).first { $0.provider.id == "spacexsi" }
            check(row?.summary == "SpaceXSI · Grok · Weekly · 76% left", "the SpaceXSI row: \"\(row?.summary ?? "nil")\"")
        }
        do {
            let (config, _, _) = try peer("monthly", mode: "billing", billing: ["creditUsagePercent": 64, "currentPeriod": ["start": 1_793_577_600, "end": 1_796_169_600], "subscription_tier": "SuperGrok Heavy"])
            let detail = try await NativeGrokTransport(configuration: config).usageDetail()
            check(detail.usage.first?.label == "Monthly" && detail.usage.first?.remainingPercent == 36, "a bare BillingConfig over 30 days: Monthly, 36% left (\(detail.usage))")
        }

        // MARK: 2. Answers that carry no reading
        print("== 2. No reading")
        for (mode, label, why) in [("plain", "a helper without _x.ai/billing (Method not found)", "This Grok version doesn't report usage. Update Grok, then refresh."),
                                   ("billing-error", "a helper whose billing request fails (auth error)", "Grok refused the usage request (error -32603)."),
                                   ("billing-nonumber", "an answer without creditUsagePercent", "Grok answered without a usage number.")] {
            let (config, records, _) = try peer(mode, mode: mode)
            let detail = try await NativeGrokTransport(configuration: config).usageDetail()
            check(detail.connectorStatus == .confirmed && detail.usage.isEmpty && detail.note == why, "\(label): signed in, no meters, says why: \"\(detail.note ?? "nil")\"")
            check(!records().map(\.method).contains("session/prompt"), "\(label): still no prompt sent")
        }
        do {
            let (config, records, _) = try peer("authfail", mode: "authfail")
            let detail = try await NativeGrokTransport(configuration: config).usageDetail()
            check(detail.connectorStatus == .unavailable && detail.usage.isEmpty && detail.note == nil && !records().map(\.method).contains(usageMethod), "a failed sign-in step: couldn't check (keeps the last reading), cause unknown, billing never asked")
        }
        do {
            let (config, records, _) = try peer("hang", mode: "billing-hang")
            let started = Date()
            let detail = try await NativeGrokTransport(configuration: config).usageDetail()
            check(detail.connectorStatus == .unavailable && detail.usage.isEmpty && detail.note == "Grok's usage check didn't finish." && Date().timeIntervalSince(started) < 40, "an unanswered billing request gives up (\(Int(Date().timeIntervalSince(started))) s): couldn't check, and says the check didn't finish")
            check(await gone(records().first { $0.method == "launch" }?.pid), "and the hung helper is stopped")
        }

        // MARK: 3. A room's live Grok session is never touched
        print("== 3. Beside a live room")
        let (config, records, peerFolder) = try peer("room", mode: "billing")
        let library = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"
        var project = Project(); project.name = "Synthetic Grok Project"; project.participants = ["grok"]
        var conversation = Conversation(); conversation.projectID = project.id; conversation.recipient = "grok"
        try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in
            if agent == "grok" { return NativeGrokTransport(configuration: config) }
            return UnavailableRemoteTestTransport(agent: agent)
        }, sqlite: false)
        defer { store.shutdown() }
        func wait(_ label: String, _ predicate: () -> Bool) async throws {
            let end = Date().addingTimeInterval(30)
            while !predicate() { guard Date() < end else { throw nativeFailure("Timed out: " + label + "; status " + store.status) }; try await Task.sleep(for: .milliseconds(10)) }
        }
        await store.start()
        try await wait("connected") { !store.connecting && store.seats["grok"]?.state == "connected" }
        store.conversation.draft = "Turn 1. Reply OK."; store.send()
        try await wait("turn 1") { !store.busy && store.conversation.messages.contains { $0.author == "Grok" && $0.state == "completed" } }
        let sessionsBefore = records().filter { $0.method == "session/new" }.count
        let promptsBefore = records().filter { $0.method == "session/prompt" }.count
        let roomPID = records().filter { $0.method == "launch" }.last?.pid
        store.refreshUsage()
        try await wait("usage read") { !store.usageLoading }
        let after = records()
        check(after.filter { $0.method == "session/new" }.count == sessionsBefore && after.filter { $0.method == "session/prompt" }.count == promptsBefore,
              "the usage read opened no session and sent no prompt, beside a room with a live Grok session")
        check(after.filter { $0.method == usageMethod }.count == 1 && after.filter { $0.method == "launch" }.count == 2, "it used a helper of its own (two launches: the room's and the read's)")
        check(roomPID.map { kill($0, 0) == 0 } == true && store.seats["grok"]?.state == "connected", "the room's helper is still running and Grok is still connected")
        let row = UsageRow.rows(store.usageBook, name: { names[$0] ?? $0 }, now: Date(timeIntervalSince1970: 1_796_000_000)).first { $0.provider.id == "spacexsi" }
        check(row?.summary == "SpaceXSI · Grok · Weekly · 76% left" && row?.readingLine(now: Date()) != nil, "the store's refresh fills the SpaceXSI row: \"\(row?.summary ?? "nil")\"")
        store.conversation.draft = "Turn 2. Reply OK."; store.send()
        try await wait("turn 2") { !store.busy && store.conversation.messages.filter { $0.author == "Grok" && $0.state == "completed" }.count == 2 }
        check(records().filter { $0.method == "session/new" }.count == sessionsBefore, "the room's next turn continues the same session")
        _ = peerFolder

        print("GrokUsageReadTests: \(checks) checks, \(failures.count) failures")
        if !failures.isEmpty { exit(1) }
    }
}
