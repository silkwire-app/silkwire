import Foundation

/// What Silkwire can send, and that a room applies it without starting a new session.
/// Synthetic only. No provider process, no credential file, no model turn.
@MainActor final class LaunchFixture: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var connects = 0
    var prompts: [String] = []
    var prepared: [RoomTeammateSetting] = []
    var order: [String] = []
    var refuse = false
    let session = "fixture-session"
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        connects += 1
        let value = ProviderIdentity(id: session, started: true)
        self.identity = value
        return value
    }
    func prepareTurn(_ setting: RoomTeammateSetting) async throws {
        order.append("prepare")
        prepared.append(setting)
        if refuse { throw nativeInputRefusal("Fixture refused the setting. Nothing was sent.") }
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        order.append("send")
        prompts.append(text)
        eventHandler?(.delta("Fixture reply"))
        eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail {
        ConnectionDetail(agent: "claude", installed: true, signedIn: true, account: "Fixture", model: "fixture", effort: "low", speed: "standard", permissions: "read", usage: [], models: [])
    }
}

@main struct TeammateLaunchTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func stamp(_ text: String) -> Double {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: text) { return date.timeIntervalSince1970 }
            return ISO8601DateFormatter().date(from: text)?.timeIntervalSince1970 ?? -1
        }
        func near(_ actual: Double?, _ expected: Double) -> Bool {
            guard let actual else { return false }
            return abs(actual - expected) < 0.001
        }

        // Claude's command keeps the session and merges fast mode into the settings object.
        let session = "fixture-session-id"
        let base = ["-p", "--verbose", "--settings", ClaudeLaunch.settingsJSON(fast: false), "--system-prompt", "policy", "--resume", session]
        let fast = ClaudeLaunch.arguments(base, setting: RoomTeammateSetting(model: "fixture-sonnet", effort: "ultracode", speed: "fast"))
        let resumeAt = fast.firstIndex(of: "--resume")
        check(resumeAt == fast.count - 2 && fast.last == session, "Claude keeps the same --resume and session id")
        check(fast.contains("--model") && fast[fast.firstIndex(of: "--model")! + 1] == "fixture-sonnet", "Claude sends the saved model")
        check(fast.contains("--effort") && fast[fast.firstIndex(of: "--effort")! + 1] == "ultracode", "Claude sends ultracode")
        check((resumeAt ?? 0) > (fast.firstIndex(of: "--model") ?? 99) && (resumeAt ?? 0) > (fast.firstIndex(of: "--effort") ?? 99), "model and effort are inserted before the session flag")
        let fastJSON = fast[fast.firstIndex(of: "--settings")! + 1]
        let fastObject = (try? JSONSerialization.jsonObject(with: Data(fastJSON.utf8))) as? [String: Any]
        check(fastObject?["disableAllHooks"] as? Bool == true && fastObject?["fastMode"] as? Bool == true, "Fast merges fastMode into the existing settings object")
        let plain = ClaudeLaunch.arguments(base, setting: RoomTeammateSetting(effort: "low", speed: "standard"))
        let plainJSON = plain[plain.firstIndex(of: "--settings")! + 1]
        check(!plainJSON.contains("fastMode") && plain.contains("--effort") && !plain.contains("--model"), "Standard omits fastMode and an empty model; a known effort is sent")
        let unknown = ClaudeLaunch.arguments(base, setting: RoomTeammateSetting(model: "bad\nmodel", effort: "turbo", speed: "standard"))
        check(!unknown.contains("--model") && !unknown.contains("--effort") && unknown.last == session, "an unknown effort and a broken model id are not sent")
        let created = ["-p", "--settings", ClaudeLaunch.settingsJSON(fast: false), "--session-id", session]
        let createdArgs = ClaudeLaunch.arguments(created, setting: RoomTeammateSetting(model: "fixture-sonnet", effort: "max"))
        check(createdArgs.last == session && createdArgs[createdArgs.count - 2] == "--session-id", "a new session keeps its --session-id")

        // Codex: the next turn on the same thread. Fast is the only non-default tier.
        check(CodexTurnPlan.serviceTier(speed: nil) == "default" && CodexTurnPlan.serviceTier(speed: "standard") == "default" && CodexTurnPlan.serviceTier(speed: "fast") == "fast", "Codex service tier is fast only when Fast was selected")
        check(CodexTurnPlan.model(RoomTeammateSetting(), fallback: "thread-model") as? String == "thread-model", "an empty Codex model leaves the thread's model")
        check(CodexTurnPlan.model(RoomTeammateSetting(model: "fixture-sol"), fallback: "thread-model") as? String == "fixture-sol", "a saved Codex model replaces the thread fallback for this turn")
        check(CodexTurnPlan.effort(RoomTeammateSetting(), fallback: "medium") as? String == "medium", "an empty Codex effort leaves the thread's effort")
        check(CodexTurnPlan.effort(RoomTeammateSetting(effort: "high"), fallback: "medium") as? String == "high", "a saved Codex effort is sent on this turn")

        // Grok: Fast is only the reported model id. A speed flag does not rewrite it.
        let reported = ["grok-4.7", "grok-4.7-build-fast", "grok-4.6", "grok-4.5"]
        check(GrokSessionPlan.modelToSend(RoomTeammateSetting(speed: "fast"), reported: reported) == nil, "a speed flag with no model sends no model")
        check(GrokSessionPlan.modelToSend(RoomTeammateSetting(model: "grok-4.7", speed: "fast"), reported: reported) == "grok-4.7", "a speed flag does not rewrite the saved model id")
        check(GrokSessionPlan.modelToSend(RoomTeammateSetting(model: "grok-4.7-build-fast"), reported: reported) == "grok-4.7-build-fast", "Fast is the reported -fast model id")
        check(GrokSessionPlan.modelToSend(RoomTeammateSetting(model: "grok-4.5"), reported: reported) == "grok-4.5", "a model without a fast sibling sends its own id")
        check(GrokSessionPlan.modelToSend(RoomTeammateSetting(model: "grok-9"), reported: reported) == nil, "an unreported model is not sent")
        check(GrokSessionPlan.modelToSend(RoomTeammateSetting(model: "grok-4.7"), reported: []) == "grok-4.7", "with no catalog, a saved id is still the one that was saved")
        check(GrokSessionPlan.speeds(model: "grok-4.7", reported: reported).isEmpty && GrokSessionPlan.speeds(model: nil, reported: []).isEmpty, "Grok offers no Speed switch")
        check(GrokSessionPlan.efforts(forModel: "grok-4.7") == ["low", "medium", "high", "xhigh"] && GrokSessionPlan.efforts(forModel: "grok-4.7-build-fast").contains("xhigh") && !GrokSessionPlan.efforts(forModel: "grok-4.5").contains("xhigh"), "Extra high is offered for 4.7 and 4.6, not for 4.5")
        let listing = """
        Signed in as fixture.

        Default model: grok-4.7

        Available models:
        * grok-4.7 (default)
        * grok-4.7-build-fast
        * grok-4.6
        * grok-4.5
        """
        let parsed = GrokSessionPlan.models(in: listing)
        check(parsed.defaultID == "grok-4.7" && parsed.models.map(\.id) == reported, "grok models text yields the printed ids and the default")
        check(parsed.models.first { $0.id == "grok-4.5" }?.efforts == ["low", "medium", "high"], "the parsed 4.5 model does not offer Extra high")

        // Claude plan meters. Utilization is already 0–100. A null row is omitted. A real 0 stays.
        let usage = """
        {"type":"control_response","response":{"response":{"rate_limits":{"limits":[{"kind":"session","percent":7,"resets_at":"2026-11-29T10:00:00.030806+00:00"},{"kind":"weekly_all","percent":44,"resets_at":"2026-11-30T12:00:00.030826+00:00"},{"kind":"weekly_scoped","percent":0,"resets_at":"2026-11-30T12:00:00+00:00","scope":{"model":{"display_name":"Fable"}}},{"kind":"weekly_scoped","scope":{"model":{"display_name":"Skipped"}}}],"five_hour":{"utilization":7},"extra_usage":{"spend":12.5}}}}}
        """
        let windows = ClaudePlanUsage.windows(inStream: usage)
        check(windows.map(\.label) == ["5 hours", "Weekly", "Weekly · Fable"], "Claude's limits rows are the 5-hour, weekly and weekly model meters")
        check(windows.map { Int($0.remainingPercent) } == [93, 56, 100], "used percent becomes remaining; a reported 0 stays 100% left")
        check(near(windows[0].resetsAt, stamp("2026-11-29T10:00:00.030806+00:00")) && near(windows[1].resetsAt, stamp("2026-11-30T12:00:00.030826+00:00")) && near(windows[2].resetsAt, stamp("2026-11-30T12:00:00+00:00")), "reset times are the ones in the reading")
        let missingFive = ClaudePlanUsage.windows(inStream: "{\"rate_limits\":{\"five_hour\":{\"utilization\":null},\"seven_day\":{\"utilization\":44,\"resets_at\":\"2026-11-30T12:00:00Z\"}}}")
        check(missingFive.map(\.label) == ["Weekly"] && Int(missingFive[0].remainingPercent) == 56, "a null utilization is omitted and is not shown as 0% or 100%")
        check(ClaudePlanUsage.windows(inStream: "").isEmpty && ClaudePlanUsage.windows(inStream: "not json").isEmpty, "an unreadable Claude reading is empty, not a percentage")
        let catalog = "{\"type\":\"control_response\",\"response\":{\"response\":{\"models\":[{\"value\":\"opus\",\"displayName\":\"Opus\",\"supportsFastMode\":true,\"supportedEffortLevels\":[\"low\",\"high\"]},{\"value\":\"hidden\",\"displayName\":\"Hidden\",\"disabled\":true},{\"value\":\"no-name\"}]}}}"
        let models = ClaudePlanUsage.models(inStream: catalog)
        check(models.map(\.id) == ["opus"] && models.map(\.name) == ["Opus"] && models.first?.supportsFastMode == true && models.first?.efforts == ["low", "high"], "list_models keeps value and displayName and drops a disabled row")
        check(ClaudePlanUsage.models(inStream: "").isEmpty && ClaudePlanUsage.models(inStream: "{\"models\":[{\"value\":\"made-up\"}]}").isEmpty, "a row without a display name is not added, and an empty read invents nothing")

        let grokUsage = "{\"windows\":[{\"label\":\"Weekly\",\"usedPercent\":30,\"windowDurationMins\":10080,\"resets_at\":\"2026-12-06T00:00:00Z\"},{\"label\":\"5 hours\",\"usedPercent\":10,\"windowDurationMins\":300},{\"label\":\"Weekly\",\"windowDurationMins\":10080}]}"
        let grokWindows = GrokPlanUsage.windows(in: grokUsage)
        check(grokWindows.count == 1 && grokWindows[0].label == "Weekly" && Int(grokWindows[0].remainingPercent) == 70 && near(grokWindows[0].resetsAt, stamp("2026-12-06T00:00:00Z")), "Grok keeps a weekly used-percent and drops a row with no percent")
        check(GrokPlanUsage.windows(in: "").isEmpty && GrokPlanUsage.windows(in: "{\"spend\":1.5}").isEmpty, "an empty Grok reading and a dollar figure are not a meter")

        // Selected is what was chosen. Ran is only what the provider reported.
        let selected = RoomTeammateSetting(model: "fixture-sonnet", effort: "xhigh", speed: "fast")
        check(TeammateRunReport.line(agent: "claude", selected: selected, ranModel: nil, ranEffort: nil, ranSpeed: nil) == "Selected: fixture-sonnet · xHigh · Fast", "Claude's selected line uses xHigh")
        check(TeammateRunReport.line(agent: "grok", selected: RoomTeammateSetting(effort: "xhigh"), ranModel: "grok-4.7", ranEffort: "high", ranSpeed: nil) == "Selected: Extra high. Ran: grok-4.7 · High", "Grok's selected line uses Extra high, and Ran uses the provider's values")
        check(TeammateRunReport.line(agent: "codex", selected: RoomTeammateSetting(), ranModel: "", ranEffort: "", ranSpeed: "") == nil, "nothing selected and nothing reported produces no line")
        check(TeammateRunReport.line(agent: "codex", selected: RoomTeammateSetting(), ranModel: "ran-model", ranEffort: nil, ranSpeed: "fast") == "Ran: ran-model · Fast", "Ran can stand alone when the provider reports it")

        let parsedSettings = NativeRoom.teamSettings(["claude": ["model": "fixture-sonnet", "effort": NSNull(), "speed": "fast"]])
        check(parsedSettings["claude"] == RoomTeammateSetting(model: "fixture-sonnet", speed: "fast"), "NSNull is unset, and a saved model and speed remain")
        check(NativeRoom.teamSettings(["claude": ["model": "", "effort": "", "speed": ""]])["claude"]?.isDefault == true, "empty strings are unset")
        check(NativeRoom.teamSettings("nope").isEmpty, "a non-map carries no settings")

        let claudeSource = (try? String(contentsOfFile: "Sources/Silkwire/NativeClaudeTransport.swift", encoding: .utf8)) ?? ""
        let codexSource = (try? String(contentsOfFile: "Sources/Silkwire/NativeCodexTransport.swift", encoding: .utf8)) ?? ""
        let grokSource = (try? String(contentsOfFile: "Sources/Silkwire/NativeGrokTransport.swift", encoding: .utf8)) ?? ""
        check(claudeSource.contains("ClaudeLaunch.arguments") && claudeSource.contains("TeammateRunReport.line"), "Claude's send goes through ClaudeLaunch and the reply line")
        check(codexSource.contains("CodexTurnPlan.serviceTier") && codexSource.contains("CodexTurnPlan.model") && codexSource.contains("TeammateRunReport.line"), "Codex's turn uses CodexTurnPlan and the reply line")
        check(grokSource.contains("setOption") && grokSource.contains("TeammateRunReport.line") && !grokSource.contains("fastMode") && !grokSource.contains("usage\", \"--json"), "Grok sets a session option, does not send fastMode, and does not launch grok usage")
        check(claudeSource.contains("readModels") && claudeSource.contains("list_models") == false, "Claude's connection detail asks for the model catalog through ClaudePlanUsage")
        let launchSource = (try? String(contentsOfFile: "Sources/Silkwire/TeammateLaunch.swift", encoding: .utf8)) ?? ""
        check(launchSource.contains("list_models") && !launchSource.contains("[\"usage\", \"--json\"]"), "the model read is list_models, and grok usage is not launched")

        // The room applies the payload on the session it already has. An empty setting is still applied.
        var holder: LaunchFixture?
        var events: [[String: Any]] = []
        let room = NativeRoom(emit: { events.append($0) }, factory: { _, _ in let made = LaunchFixture(); holder = made; return made })
        await room.dispatch(["action": "connect", "conversationID": UUID().uuidString, "participants": ["claude"]])
        func wait(_ predicate: () -> Bool) async {
            for _ in 0..<200 { if predicate() { return }; try? await Task.sleep(for: .milliseconds(5)) }
        }
        let first = UUID().uuidString
        await room.dispatch(["action": "send", "requestId": first, "text": "fixture one", "targets": ["claude"], "teamSettings": ["claude": ["model": "fixture-sonnet", "effort": "high", "speed": "fast"]]])
        await wait { events.contains { $0["type"] as? String == "settled" && $0["requestId"] as? String == first } }
        let second = UUID().uuidString
        await room.dispatch(["action": "send", "requestId": second, "text": "fixture two", "targets": ["claude"], "teamSettings": ["claude": ["model": NSNull(), "effort": "", "speed": NSNull()]]])
        await wait { events.contains { $0["type"] as? String == "settled" && $0["requestId"] as? String == second } }
        let third = UUID().uuidString
        await room.dispatch(["action": "send", "requestId": third, "text": "fixture three", "targets": ["claude"]])
        await wait { events.contains { $0["type"] as? String == "settled" && $0["requestId"] as? String == third } }
        let fixture = holder
        check(fixture?.connects == 1 && fixture?.identity?.id == fixture?.session, "changing a setting does not open a new session")
        check(fixture?.prepared.first == RoomTeammateSetting(model: "fixture-sonnet", effort: "high", speed: "fast"), "the first send applies the captured model, effort and speed")
        check(fixture?.prepared.dropFirst().allSatisfy { $0.isDefault } == true && fixture?.prepared.count == 3, "an empty or missing setting is still applied, so a previous Fast is cleared")
        check(fixture?.order == ["prepare", "send", "prepare", "send", "prepare", "send"], "the setting is applied before the prompt")
        let sent = fixture?.prompts.count ?? 0
        fixture?.refuse = true
        let refused = UUID().uuidString
        await room.dispatch(["action": "send", "requestId": refused, "text": "fixture refused", "targets": ["claude"], "teamSettings": ["claude": ["effort": "max"]]])
        await wait { events.contains { $0["type"] as? String == "finished" && $0["requestId"] as? String == refused } }
        check(fixture?.prompts.count == sent && fixture?.connects == 1 && fixture?.identity?.id == fixture?.session, "a refused setting sends nothing and keeps the session")
        check(events.contains { $0["type"] as? String == "finished" && $0["requestId"] as? String == refused && $0["status"] as? String == "failed" && ($0["message"] as? String ?? "").contains("Nothing was sent") }, "the refusal is the reply, and the teammate is not marked sent")
        check(!events.contains { $0["type"] as? String == "connection" && $0["state"] as? String == "disconnected" }, "a refused setting leaves the teammate connected")

        print("TeammateLaunchTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
