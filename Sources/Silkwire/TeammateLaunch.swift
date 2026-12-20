import Foundation

/// What Silkwire can actually send for model, effort and speed, and how a plan meter is read.
/// Pure: no process, no credential file, no room reset. A nil field is "not set here"
/// and is left off the provider command so the provider's own default stands.
enum ClaudeLaunch {
    /// Installed Claude Code 2.1.332 accepts these `--effort` values. `ultracode` is accepted
    /// by that CLI (an unknown level prints a warning; ultracode does not). It is not invented.
    static let efforts = ["low", "medium", "high", "xhigh", "max", "ultracode"]

    /// The same `--settings` object the conversation already sends, plus fast mode only when
    /// Speed is Fast. Standard omits `fastMode` (the CLI default). `disableAllHooks` stays.
    static func settingsJSON(fast: Bool) -> String {
        var object: [String: Any] = ["disableAllHooks": true]
        if fast { object["fastMode"] = true }
        return (try? nativeJSON(object)) ?? "{\"disableAllHooks\":true}"
    }

    /// Puts `--model`, `--effort` and the settings JSON on an existing argument list.
    /// The session flag (`--resume` or `--session-id`) and its id are not moved or replaced.
    static func arguments(_ args: [String], setting: RoomTeammateSetting) -> [String] {
        var args = args
        if let index = args.firstIndex(of: "--settings"), index + 1 < args.count {
            args[index + 1] = settingsJSON(fast: setting.speed == "fast")
        }
        var extra: [String] = []
        if let model = setting.model, !model.isEmpty, !model.contains("\0"), !model.contains("\n") {
            extra += ["--model", model]
        }
        if let effort = setting.effort, efforts.contains(effort) {
            extra += ["--effort", effort]
        }
        guard !extra.isEmpty else { return args }
        if let index = args.firstIndex(of: "--resume") ?? args.firstIndex(of: "--session-id") {
            args.insert(contentsOf: extra, at: index)
        } else {
            args.append(contentsOf: extra)
        }
        return args
    }

    /// A separate process from the room. No session id, so it cannot resume or replace one.
    static func usageProbeArguments() -> [String] {
        ["-p", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json",
         "--permission-mode", "dontAsk", "--permission-prompts", "none", "--tools", "",
         "--strict-mcp-config", "--mcp-config", "{\"mcpServers\":{}}",
         "--setting-sources", "", "--settings", settingsJSON(fast: false),
         "--disable-slash-commands", "--no-chrome", "--restricted"]
    }

    static func usageProbeInput() -> String {
        let object: [String: Any] = ["request": ["subtype": "get_usage"], "request_id": "silkwire-usage", "type": "control_request"]
        return ((try? nativeJSON(object)) ?? "") + "\n"
    }
}

/// Codex app-server fields on the existing thread's next turn. Not a new thread.
enum CodexTurnPlan {
    /// Standard leaves the tier at the thread's included default. Fast is the only other value.
    static func serviceTier(speed: String?) -> String { speed == "fast" ? "fast" : "default" }

    static func model(_ setting: RoomTeammateSetting, fallback: Any) -> Any {
        if let model = setting.model, !model.isEmpty { return model }
        return fallback
    }

    static func effort(_ setting: RoomTeammateSetting, fallback: Any) -> Any {
        if let effort = setting.effort, !effort.isEmpty { return effort }
        return fallback
    }
}

/// Grok ACP `session/set_config_option` on the session that already exists.
/// There is no Speed switch. Fast is only the reported model id that ends in
/// `-fast` (the installed CLI prints `grok-4.7-build-fast`). A boolean speed
/// flag is rejected by the helper, and Silkwire does not send one.
enum GrokSessionPlan {
    /// ACP `reasoning_effort` ids the helper documents. "Extra high" is `xhigh`.
    /// `minimal` is also accepted by the helper; it is not offered because this
    /// build was asked for Low, Medium, High and Extra high.
    static let efforts = ["low", "medium", "high", "xhigh"]

    /// Extra high only for models documented to accept it: grok-4.7, grok-4.6, and the
    /// 4.7 fast sibling. grok-4.5 and an unknown model get Low, Medium and High.
    static func efforts(forModel id: String) -> [String] {
        let base = baseID(id)
        if base == "grok-4.7" || base == "grok-4.6" { return efforts }
        return ["low", "medium", "high"]
    }

    static func configParams(sessionID: String, configID: String, value: String) -> [String: Any] {
        ["sessionId": sessionID, "configId": configID, "value": ["value": value]]
    }

    static func baseID(_ id: String) -> String {
        id.hasSuffix("-build-fast") ? String(id.dropLast("-build-fast".count)) : id
    }

    /// Grok has no Speed switch. The fast model is chosen by its id.
    static func speeds(model: String?, reported: [String]) -> [String] {
        _ = (model, reported)
        return []
    }

    /// The model id to send. Nil means "don't send a model" (provider default).
    /// The id is sent as saved, including a `-fast` id, and only when that exact
    /// id was reported. An empty catalog still sends a saved id. Nothing is invented.
    static func modelToSend(_ setting: RoomTeammateSetting, reported: [String]) -> String? {
        guard let model = setting.model, !model.isEmpty, !model.contains("\0"), !model.contains("\n") else { return nil }
        if reported.isEmpty || reported.contains(model) { return model }
        return nil
    }

    /// Current values from a `session/set_config_option` result. Missing values are omitted.
    static func currentValues(_ result: [String: Any]) -> [String: String] {
        let options = (result["configOptions"] as? [[String: Any]]) ?? (result["options"] as? [[String: Any]]) ?? []
        var map: [String: String] = [:]
        for option in options {
            guard let id = option["id"] as? String ?? option["configId"] as? String else { continue }
            if let value = stringValue(option["currentValue"] ?? option["value"]) { map[id] = value }
        }
        return map
    }

    static func stringValue(_ value: Any?) -> String? {
        if let text = value as? String, !text.isEmpty { return text }
        if let object = value as? [String: Any] { return stringValue(object["value"] ?? object["id"]) }
        return nil
    }

    /// `grok models` text. Only ids the command printed. No sample names.
    static func models(in text: String) -> (defaultID: String?, models: [ConnectionModel]) {
        var defaultID: String?
        var ids: [String] = []
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Default model:") {
                let id = line.dropFirst("Default model:".count).trimmingCharacters(in: .whitespaces)
                if !id.isEmpty { defaultID = id }
                continue
            }
            guard line.hasPrefix("*") || line.hasPrefix("-") else { continue }
            var id = line.dropFirst().trimmingCharacters(in: .whitespaces)
            if let range = id.range(of: " (default)") { id.removeSubrange(range) }
            let name = String(id)
            guard !name.isEmpty, !name.contains(" "), !ids.contains(name) else { continue }
            ids.append(name)
        }
        let models = ids.map { ConnectionModel(id: $0, name: $0, efforts: efforts(forModel: $0)) }
        return (defaultID, models)
    }
}

/// Claude Code `get_usage` (the same object T3 Code's Limits view reads).
/// Utilization on this object is already 0–100. A null utilization is omitted.
/// Dollar fields (`extra_usage`, `spend`, token cost) are not a plan meter.
enum ClaudePlanUsage {
    static func windows(inStream text: String) -> [UsageWindow] {
        var found: [UsageWindow] = []
        for line in text.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let limits = rateLimits(in: object) else { continue }
            let parsed = windows(from: limits)
            if !parsed.isEmpty { found = parsed }
        }
        return found
    }

    static func rateLimits(in object: [String: Any]) -> [String: Any]? {
        if let limits = object["rate_limits"] as? [String: Any] { return limits }
        if let response = object["response"] as? [String: Any] {
            if let inner = response["response"] as? [String: Any], let limits = inner["rate_limits"] as? [String: Any] { return limits }
            if let limits = response["rate_limits"] as? [String: Any] { return limits }
        }
        return nil
    }

    /// Prefer the `limits` rows (session, weekly, weekly scoped). They are one row per meter.
    static func windows(from limits: [String: Any]) -> [UsageWindow] {
        if let rows = limits["limits"] as? [[String: Any]] {
            let parsed = rows.compactMap { window(from: $0, percentKey: "percent") }
            if !parsed.isEmpty { return parsed }
        }
        var windows: [UsageWindow] = []
        if let five = limits["five_hour"] as? [String: Any], let window = window(from: five, kind: "five_hour", percentKey: "utilization") { windows.append(window) }
        if let week = limits["seven_day"] as? [String: Any], let window = window(from: week, kind: "seven_day", percentKey: "utilization") { windows.append(window) }
        for item in limits["model_scoped"] as? [[String: Any]] ?? [] {
            if let window = window(from: item, kind: "weekly_scoped", percentKey: "utilization") { windows.append(window) }
        }
        return windows
    }

    static func window(from row: [String: Any], kind: String? = nil, percentKey: String) -> UsageWindow? {
        guard let used = number(row[percentKey]), used.isFinite, (0...100).contains(used) else { return nil }
        let resolved = kind ?? row["kind"] as? String ?? ""
        guard let label = label(kind: resolved, row: row) else { return nil }
        return UsageWindow(label: label, remainingPercent: max(0, min(100, 100 - used)), resetsAt: resets(row["resets_at"] ?? row["resetsAt"]))
    }

    static func label(kind: String, row: [String: Any]) -> String? {
        switch kind {
        case "session", "five_hour": return "5 hours"
        case "weekly_all", "seven_day": return "Weekly"
        case "weekly_scoped":
            let name = ((row["scope"] as? [String: Any])?["model"] as? [String: Any])?["display_name"] as? String ?? row["display_name"] as? String
            guard let name, !name.isEmpty else { return nil }
            return "Weekly · " + name
        default:
            return nil
        }
    }

    static func number(_ value: Any?) -> Double? {
        if let value = value as? Double { return value.isFinite ? value : nil }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue.isFinite ? value.doubleValue : nil }
        return nil
    }

    static func resets(_ value: Any?) -> Double? {
        if let number = number(value) { return number > 1e12 ? number / 1000 : number }
        guard let text = value as? String else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date.timeIntervalSince1970 }
        return ISO8601DateFormatter().date(from: text)?.timeIntervalSince1970
    }

    static let missingNote = "Claude's signed-in CLI did not return a 5-hour, weekly, or weekly model meter (get_usage). Nothing is shown for the missing meter."

    /// `list_models` rows. `value` is what `--model` sends. `displayName` is the picker label.
    /// A disabled row is visible to the CLI and not selectable, so it is omitted.
    /// Ids are never invented: an empty stream yields an empty list.
    static func models(inStream text: String) -> [ConnectionModel] {
        var found: [ConnectionModel] = []
        var seen = Set<String>()
        for line in text.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            for row in modelRows(in: object) {
                guard let model = model(from: row), !seen.contains(model.id) else { continue }
                seen.insert(model.id)
                found.append(model)
            }
        }
        return found
    }

    private static func modelRows(in node: Any) -> [[String: Any]] {
        var rows: [[String: Any]] = []
        if let object = node as? [String: Any] {
            if let models = object["models"] as? [[String: Any]] { rows += models }
            for value in object.values { rows += modelRows(in: value) }
        } else if let list = node as? [Any] {
            for value in list { rows += modelRows(in: value) }
        }
        return rows
    }

    private static func model(from row: [String: Any]) -> ConnectionModel? {
        guard let value = row["value"] as? String, !value.isEmpty, !value.contains("\0"), !value.contains("\n"),
              let name = row["displayName"] as? String, !name.isEmpty else { return nil }
        if row["disabled"] as? Bool == true { return nil }
        let efforts = (row["supportedEffortLevels"] as? [String])?.filter { !$0.isEmpty } ?? []
        let fast = (row["supportsFastMode"] as? Bool) == true
        return ConnectionModel(id: value, name: name, efforts: efforts, supportsFastMode: fast ? true : nil)
    }

    /// One short process. Writes the control request and closes input. No user prompt, no session id.
    @MainActor static func read(executable: String, directory: URL, environment: [String: String]) async -> (windows: [UsageWindow], missing: String?) {
        let box = ProbeBox()
        do {
            let process = try NativeProcess(executable: executable, arguments: ClaudeLaunch.usageProbeArguments(), directory: directory, environment: environment, stdout: { box.append($0) }, stderr: { _ in }, onExit: { code in box.finish(code) })
            try process.write(Data(ClaudeLaunch.usageProbeInput().utf8))
            process.closeInput()
            let exit = await box.wait(seconds: 20)
            let windows = windows(inStream: box.text)
            if exit != 0 || windows.isEmpty { return ([], missingNote) }
            return (windows, nil)
        } catch {
            return ([], missingNote)
        }
    }

    /// Same kind of process as the usage read: one control request, no user message,
    /// no session id. `--no-session-persistence` keeps the read from writing a session.
    @MainActor static func readModels(executable: String, directory: URL, environment: [String: String]) async -> [ConnectionModel] {
        let box = ProbeBox()
        do {
            var arguments = ClaudeLaunch.usageProbeArguments()
            arguments.append("--no-session-persistence")
            let request: [String: Any] = ["request": ["subtype": "list_models"], "request_id": "silkwire-models", "type": "control_request"]
            let input = ((try? nativeJSON(request)) ?? "") + "\n"
            let process = try NativeProcess(executable: executable, arguments: arguments, directory: directory, environment: environment, stdout: { box.append($0) }, stderr: { _ in }, onExit: { code in box.finish(code) })
            try process.write(Data(input.utf8))
            process.closeInput()
            let exit = await box.wait(seconds: 20)
            let models = models(inStream: box.text)
            if exit != 0 || models.isEmpty { return [] }
            return models
        } catch {
            return []
        }
    }
}

@MainActor private final class ProbeBox {
    private var data = Data()
    private var continuation: CheckedContinuation<Int32, Never>?
    private var exitCode: Int32?
    var text: String { String(decoding: data, as: UTF8.self) }
    func append(_ chunk: Data) {
        guard data.count < 256_000 else { return }
        data.append(chunk.prefix(256_000 - data.count))
    }
    func finish(_ code: Int32) {
        exitCode = code
        continuation?.resume(returning: code)
        continuation = nil
    }
    func wait(seconds: Double) async -> Int32 {
        if let exitCode { return exitCode }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                guard self.continuation != nil else { return }
                self.finish(-1)
            }
        }
    }
}

/// Grok's plan meter. `grok usage --json` needs Grok's background service and is not used; the
/// reading comes from Grok Build's own usage request on a helper of Silkwire's own (see
/// `GrokPlanUsage.billingMethod`). A missing meter stays missing. `windows(in:)` is the parser
/// for a future JSON body.
/// sidebar-usage-1: Grok Build's plan reading, as its usage request answers it.
struct GrokPlanReading: Equatable {
    var windows: [UsageWindow]
    /// The answer's `subscription_tier`, when it gives one (shown nowhere yet; kept for the report).
    var tier: String?
}

enum GrokPlanUsage {
    static let missingNote = "Grok's plan usage comes from Silkwire's own usage check (Refresh in the Usage corner), not from this connection check."
    /// grok-parity-1 (Dec 5): Grok Build's own usage request, the one its /usage panel sends: an ACP
    /// extension method, answered from grok.com's billing service with the helper's own sign-in.
    /// The leading underscore is part of the name (ACP marks extension methods with it; Enjoy sends
    /// exactly this). "x.ai/billing" without it is answered -32601 Method not found by grok 1.0.100
    /// and 1.0.104, which is why the corner was empty before. Verified live on grok 1.0.104, Dec 5.
    /// Tests spell the name out themselves and never read this constant.
    static let billingMethod = "_x.ai/billing"
    static let billingNote = "Plan usage from Grok Build (its /usage reading)."

    // Why the corner has no Grok number. Short: the sidebar shows them on two lines at most.
    /// -32601: the installed Grok doesn't know the usage request.
    static let notSupportedNote = "This Grok version doesn't report usage. Update Grok, then refresh."
    /// Any other refusal (for example, grok.com's billing service wants a fresh sign-in).
    static func refusedNote(_ code: Int) -> String { code == -32601 ? notSupportedNote : "Grok refused the usage request (error \(code))." }
    /// Answered, but with no usable creditUsagePercent.
    static let noNumberNote = "Grok answered without a usage number."
    static let helperNote = "Grok's helper couldn't start to read usage."
    static let timedOutNote = "Grok's usage check didn't finish."
    static let signedOutNote = "Signed out of Grok."
    static let missingAppNote = "Grok isn't installed."

    /// The usage answer: BillingConfigResponse { config: BillingConfig, subscription_tier }. Live on
    /// grok 1.0.104 (Dec 5) it is { config: { billingPeriodStart, billingPeriodEnd, creditUsagePercent,
    /// currentPeriod: { start, end, type: "USAGE_PERIOD_TYPE_WEEKLY" }, isUnifiedBillingUser,
    /// prepaidBalance: { val } }, subscription_tier }, dates like "2026-12-04T01:37:16.965+00:00".
    /// A bare BillingConfig is read the same way. The window is the current period, named by its
    /// type (else its length); it resets at currentPeriod.end (else billingPeriodEnd).
    /// No creditUsagePercent, or one outside 0–100, is no meter (never shown as 0% or 100%).
    static func reading(_ result: Any?) -> GrokPlanReading {
        guard let object = result as? [String: Any] else { return GrokPlanReading(windows: []) }
        let config = object["config"] as? [String: Any] ?? object
        let tier = (object["subscription_tier"] ?? object["subscriptionTier"]) as? String
        guard let used = ClaudePlanUsage.number(config["creditUsagePercent"] ?? config["credit_usage_percent"]), used.isFinite, (0...100).contains(used) else {
            return GrokPlanReading(windows: [], tier: tier)
        }
        let period = (config["currentPeriod"] ?? config["current_period"]) as? [String: Any]
        let start = ClaudePlanUsage.resets(period?["start"] ?? config["billingPeriodStart"])
        let end = ClaudePlanUsage.resets(period?["end"] ?? config["billingPeriodEnd"])
        let name = label(type: period?["type"] as? String) ?? label(start: start, end: end)
        return GrokPlanReading(windows: [UsageWindow(label: name, remainingPercent: max(0, min(100, 100 - used)), resetsAt: end)], tier: tier)
    }
    /// "USAGE_PERIOD_TYPE_WEEKLY" → "Weekly"; nil for a type it doesn't know.
    static func label(type: String?) -> String? {
        guard let type = type?.uppercased() else { return nil }
        if type.hasSuffix("_DAILY") || type.hasSuffix("_DAY") { return "Daily" }
        if type.hasSuffix("_WEEKLY") || type.hasSuffix("_WEEK") { return "Weekly" }
        if type.hasSuffix("_MONTHLY") || type.hasSuffix("_MONTH") { return "Monthly" }
        return nil
    }
    /// "Weekly", "Monthly" or "Daily" by the period's length; otherwise "Billing period".
    static func label(start: Double?, end: Double?) -> String {
        guard let start, let end, end > start else { return "Billing period" }
        let days = (end - start) / 86_400
        if (0.9...1.1).contains(days) { return "Daily" }
        if (6.5...7.5).contains(days) { return "Weekly" }
        if (27.5...31.5).contains(days) { return "Monthly" }
        return "Billing period"
    }

    /// A weekly used-percent, already 0–100, only when the JSON actually has one.
    /// Token cost and an empty body are not a meter.
    static func windows(in text: String) -> [UsageWindow] {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let rows = (object["windows"] as? [[String: Any]]) ?? (object["rateLimits"] as? [[String: Any]]) ?? []
        return rows.compactMap { row in
            guard let used = ClaudePlanUsage.number(row["usedPercent"] ?? row["percent"]), used.isFinite, (0...100).contains(used) else { return nil }
            let minutes = row["windowDurationMins"] as? Int
            let raw = row["label"] as? String
            let weekly = minutes == 10080 || raw?.localizedCaseInsensitiveContains("week") == true
            guard weekly else { return nil }
            return UsageWindow(label: "Weekly", remainingPercent: max(0, min(100, 100 - used)), resetsAt: ClaudePlanUsage.resets(row["resetsAt"] ?? row["resets_at"]))
        }
    }

    /// Does not launch grok. See the type comment.
    @MainActor static func read(executable: String, directory: URL, environment: [String: String]) async -> (windows: [UsageWindow], missing: String?) {
        _ = (executable, directory, environment)
        return ([], missingNote)
    }
}

/// A finished reply's receipt: what was selected, and what the provider reported it ran. Stored
/// on the message (detail, replyModel); never drawn in chat (Polish 4).
enum TeammateRunReport {
    static let ranPrefix = "Ran: "
    /// What the provider confirmed it ran for a teammate's latest finished reply in a room: the
    /// "Ran: …" part of that reply's line, or nil when the provider reported nothing (or the
    /// latest reply didn't finish). Never the selection, which is only what was asked for.
    static func confirmed(in messages: [Message], author: String) -> String? {
        guard let latest = messages.last(where: { $0.author == author && $0.state != "sent" }),
              latest.state == "completed", let detail = latest.detail,
              let range = detail.range(of: ranPrefix) else { return nil }
        let ran = detail[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return ran.isEmpty ? nil : ran
    }
    static func line(agent: String, selected: RoomTeammateSetting, ranModel: String?, ranEffort: String?, ranSpeed: String?) -> String? {
        var parts: [String] = []
        let selectedBits = [selected.model, selected.effort.map { TeamSettingsCatalog.label($0, agent: agent) }, selected.speed.map { TeamSettingsCatalog.label($0, agent: agent) }].compactMap { $0 }
        if !selectedBits.isEmpty { parts.append("Selected: " + selectedBits.joined(separator: " · ")) }
        var ranBits: [String] = []
        if let ranModel, !ranModel.isEmpty { ranBits.append(ranModel) }
        if let ranEffort, !ranEffort.isEmpty { ranBits.append(TeamSettingsCatalog.label(ranEffort, agent: agent)) }
        if let ranSpeed, !ranSpeed.isEmpty { ranBits.append(TeamSettingsCatalog.label(ranSpeed, agent: agent)) }
        if !ranBits.isEmpty { parts.append("Ran: " + ranBits.joined(separator: " · ")) }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: ". ")
    }

    /// The model the provider said it ran. Nil when unknown — never filled from the selection.
    static func replyModel(_ ranModel: String?) -> String? {
        guard let ranModel else { return nil }
        let trimmed = ranModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Pulls the ran model out of a "Ran: …" detail line written by `line`.
    /// The model is the first piece before " · ". Periods in the name stay ("GLM-5.3 Flash").
    static func replyModel(fromDetail detail: String?) -> String? {
        guard let detail, let marker = detail.range(of: "Ran: ") else { return nil }
        let after = detail[marker.upperBound...]
        let model = after.split(separator: "·", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let model, !model.isEmpty else { return nil }
        return model
    }

    /// True when a reply's detail is only this run report ("Selected: …", "Ran: …"). Chat never
    /// shows it (Polish 4): the receipt stays stored on the message, and the model shows only on
    /// Teammates as "Last reply". Anything else in a detail (a failure, "Passed") still shows.
    static func isReport(_ detail: String?) -> Bool {
        guard let detail = detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty else { return false }
        return detail.hasPrefix("Selected: ") || detail.hasPrefix(ranPrefix)
    }
}
