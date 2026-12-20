import Foundation

/// Model, effort and speed for one teammate: a room's overrides, an app default, or an earlier
/// preview pick. A nil field always means "not set here", so an untouched room stores nothing.
///
/// The room sends the effective setting (room override, else app default) on the next message.
/// Legacy Team-panel preview picks are not sent. Changing a setting does not reset the room.
struct RoomTeammateSetting: Codable, Equatable {
    var model: String?
    var effort: String?
    var speed: String?
    var isDefault: Bool { model == nil && effort == nil && speed == nil }
}

/// Who decides one setting for one teammate (Settings redesign, step 2).
enum TeammateSettingAccess: Equatable {
    /// Silkwire offers real choices and sends them on the next message.
    case silkwire
    /// The teammate's gateway sets it. Silkwire shows "Set in <name>'s gateway"
    /// instead of a control, and sends nothing.
    case gateway
    /// Nothing to choose. Kept so older call sites still compile; no current teammate uses it.
    case locked
}

enum TeamSettingsCatalog {
    struct ModelOption: Equatable, Identifiable {
        var id: String
        var name: String
        var efforts: [String]
        /// True only when the connector reported that this model accepts Fast.
        var supportsFastMode: Bool = false
    }
    struct Choices: Equatable {
        /// Only what the connector reported. Empty means the model list is not reported.
        var models: [ModelOption]
        var speeds: [String]
        /// A fixed set of effort levels that doesn't depend on the model (Claude's CLI levels).
        /// nil means effort levels come from the reported models.
        var efforts: [String]? = nil
        var modelsReported: Bool { !models.isEmpty }
    }

    static let speeds = ["standard", "fast"]

    /// Not one of the connectors Silkwire drives directly.
    static func isManaged(_ agent: String) -> Bool { agent != "claude" && agent != "codex" && agent != "grok" }

    /// Eve, Hedy and any later gateway teammate: everyone but Claude, Codex and Grok.
    static func isOpenClaw(_ agent: String) -> Bool { !["claude", "codex", "grok"].contains(agent) }

    /// Who decides each setting:
    /// - Claude, Codex and Grok: Silkwire sends the choice on the next message.
    /// - Eve, Hedy and any later gateway teammate: model, effort and speed are set in
    ///   their gateway. Silkwire shows that and sends nothing.
    static func access(_ agent: String, _ field: TeammateSettingField) -> TeammateSettingAccess {
        if isOpenClaw(agent) { return .gateway }
        return .silkwire
    }

    /// What a gateway-set setting says instead of a control, e.g. "Set in Eve's gateway".
    static func gatewayNote(name: String) -> String { "Set in \(name)'s gateway" }

    /// What a setting nobody changed follows: the provider's default, or for a gateway teammate the gateway's.
    static func defaultLabel(_ agent: String) -> String { isOpenClaw(agent) ? "Gateway default" : "Provider default" }

    static func choices(for agent: String, detail: ConnectionDetail?) -> Choices {
        if isOpenClaw(agent) { return Choices(models: [], speeds: [], efforts: nil) }
        let models = (detail?.models ?? []).map { ModelOption(id: $0.id, name: $0.name, efforts: $0.efforts, supportsFastMode: $0.supportsFastMode == true) }
        if agent == "claude" {
            // Claude's effort and speed are the CLI's fixed set. They do not wait on a model list.
            return Choices(models: models, speeds: speeds, efforts: ClaudeLaunch.efforts)
        }
        if agent == "grok" {
            // With no reported model, Extra high is not offered: the running model is unknown.
            let fixed: [String]? = models.isEmpty ? ["low", "medium", "high"] : nil
            return Choices(models: models, speeds: [], efforts: fixed)
        }
        // Codex: effort comes from the reported model. Speed is service tier and can always be sent.
        return Choices(models: models, speeds: speeds)
    }

    /// Speeds Silkwire can send for this selection.
    /// Grok has no Speed switch: Fast is a model id in the model list.
    /// Claude offers Fast only when the selected row (or the reported `default` row,
    /// when nothing is selected) says it supports fast mode. With no model list yet,
    /// Fast stays available because the CLI accepts `--settings` `fastMode`.
    static func offeredSpeeds(agent: String, setting: RoomTeammateSetting, choices: Choices) -> [String] {
        // Call sites that predate a teammate argument keep whatever that catalog already offers.
        if agent.isEmpty { return choices.speeds }
        guard access(agent, .speed) == .silkwire else { return [] }
        if agent == "grok" { return [] }
        if agent == "claude" {
            guard !choices.models.isEmpty else { return speeds }
            let selected = setting.model.flatMap { id in choices.models.first { $0.id == id } }
            let row = selected ?? choices.models.first { $0.id == "default" }
            return row?.supportsFastMode == true ? speeds : ["standard"]
        }
        return speeds
    }

    /// We cannot tell which model Default resolves to, so it offers only levels every model supports.
    /// A model that reports no levels offers none: Silkwire never invents them.
    /// Claude's levels are the CLI's fixed set, so they are offered even when no model was reported.
    static func efforts(for setting: RoomTeammateSetting, choices: Choices) -> [String] {
        if let fixed = choices.efforts { return fixed }
        if let id = setting.model, let model = choices.models.first(where: { $0.id == id }) { return model.efforts }
        guard let first = choices.models.first else { return [] }
        return first.efforts.filter { level in choices.models.allSatisfy { $0.efforts.contains(level) } }
    }

    /// Changing the model drops an effort or speed the new model doesn't offer.
    /// `app` is the app default the room falls back to, so "App default" judges the effort
    /// against the model the room would really use.
    static func choosing(model: String?, from current: RoomTeammateSetting, app: RoomTeammateSetting? = nil, choices: Choices, agent: String = "") -> RoomTeammateSetting {
        var next = current
        next.model = model
        let used = TeammateDefaults.resolve(override: next, app: app).setting
        if let effort = next.effort, !efforts(for: used, choices: choices).contains(effort) { next.effort = nil }
        let allowed = offeredSpeeds(agent: agent, setting: used, choices: choices)
        if let speed = next.speed, !allowed.contains(speed) { next.speed = nil }
        return next
    }

    /// Only choices that really exist reach a saved chat. A sample pick can't survive real choices arriving.
    static func sanitized(_ setting: RoomTeammateSetting, choices: Choices, agent: String = "") -> RoomTeammateSetting {
        var next = setting
        if let model = next.model, !choices.models.contains(where: { $0.id == model }) { next.model = nil }
        if let effort = next.effort, !efforts(for: next, choices: choices).contains(effort) { next.effort = nil }
        if let speed = next.speed, !offeredSpeeds(agent: agent, setting: next, choices: choices).contains(speed) { next.speed = nil }
        return next
    }

    /// Fits the window, with room for the popover's edges, down to a width the columns can still use.
    static func panelWidth(available: CGFloat?) -> CGFloat { max(520, min(745, available.map { $0 - 32 } ?? 745)) }

    /// The footer says exactly what happens to this teammate's picks.
    static func previewNote(agent: String, choices: Choices, name: String? = nil) -> String {
        if isOpenClaw(agent) { return gatewayNote(name: name ?? agent) + "." }
        if agent == "claude", !choices.modelsReported {
            return "Model list not reported, so there is no model to pick. Effort and speed are sent on the next message. This room keeps its session."
        }
        if agent == "grok", !choices.modelsReported {
            return "Model list not reported. Effort is sent on the next message. This room keeps its session."
        }
        return "Sent on the next message. This room keeps its session."
    }

    /// While the panel is open, only shortcuts that leave the window or app pass through.
    /// Paste, cut, undo and everything else that could touch the draft stay here.
    static func panelHoldsCommand(_ characters: String?) -> Bool {
        !["q", "w", "h", "m"].contains((characters ?? "").lowercased())
    }

    /// Keyboard stops in Tab order: t: teammate, m: model, e: effort, s: speed, r: reset.
    /// An empty value means the provider default (speed: Standard).
    /// A gateway teammate has only the teammate stop. Grok has no speed stop: Fast is a
    /// model id. Claude offers effort even when no model was reported, and speed when
    /// Fast can be sent.
    static func keyStops(agents: [String], agent: String, setting: RoomTeammateSetting, effective: RoomTeammateSetting? = nil, choices: Choices) -> [String] {
        var stops = agents.map { "t:" + $0 }
        let used = effective ?? setting
        if access(agent, .model) == .silkwire, !choices.models.isEmpty {
            stops += ["m:"] + choices.models.map { "m:" + $0.id }
        }
        if access(agent, .effort) == .silkwire {
            let levels = efforts(for: used, choices: choices)
            if !levels.isEmpty { stops += ["e:"] + levels.map { "e:" + $0 } }
        }
        if access(agent, .speed) == .silkwire, agent != "grok" {
            let speedOptions = offeredSpeeds(agent: agent, setting: used, choices: choices)
            if speedOptions.contains("fast") { stops += ["s:"] + speeds.map { "s:" + $0 } }
        }
        if !setting.isDefault, access(agent, .model) == .silkwire || access(agent, .effort) == .silkwire { stops.append("r:") }
        return stops
    }

    static func nextStop(after current: String?, in stops: [String], backward: Bool) -> String? {
        guard !stops.isEmpty else { return nil }
        guard let current, let index = stops.firstIndex(of: current) else { return backward ? stops.last : stops.first }
        return stops[(index + (backward ? stops.count - 1 : 1)) % stops.count]
    }

    /// Grok's `xhigh` is "Extra high". Claude's is "xHigh", matching Claude Code.
    static func label(_ value: String, agent: String = "") -> String {
        switch value.lowercased() {
        case "xhigh": return agent == "grok" ? "Extra high" : "xHigh"
        case "ultracode": return "Ultracode"
        default: return value.prefix(1).uppercased() + value.dropFirst()
        }
    }

    /// Top settings say what they cost, right where they are picked (Jason). No numbers are
    /// invented: providers' real figures can replace these words when a connector reports them.
    static func costNote(effort: String) -> String? {
        switch effort.lowercased() {
        case "xhigh": return "xHigh uses your allowance faster. On an API account it costs more."
        case "max", "ultra", "ultracode": return "\(label(effort)) uses your allowance much faster. On an API account it costs more."
        default: return nil
        }
    }
    static func costNote(speed: String) -> String? {
        speed.lowercased() == "fast" ? "Fast uses your plan faster." : nil
    }
    static func isCostly(effort: String) -> Bool { costNote(effort: effort) != nil }
    static func isCostly(speed: String) -> Bool { costNote(speed: speed) != nil }
    static func costNotes(for setting: RoomTeammateSetting) -> [String] {
        [setting.effort.flatMap { costNote(effort: $0) }, setting.speed.flatMap { costNote(speed: $0) }].compactMap { $0 }
    }

    /// One line per teammate in the panel's list: what this room changed, or what it follows.
    /// The 9b9888f call shape: a plain setting, read as this room's own choices with no app default.
    static func summary(_ setting: RoomTeammateSetting, agent: String, choices: Choices) -> String {
        summary(TeammateDefaults.resolve(override: setting, app: nil), agent: agent, choices: choices)
    }

    static func summary(_ effective: EffectiveTeammateSetting, agent: String, choices: Choices) -> String {
        let own = TeammateSettingField.allCases.filter { effective.source($0) == .room }
        if own.isEmpty {
            if TeammateSettingField.allCases.contains(where: { effective.source($0) == .app }) { return "App default" }
            return isOpenClaw(agent) ? "Managed by OpenClaw" : "Provider default"
        }
        let catalog = choices.models.map { ConnectionModel(id: $0.id, name: $0.name, efforts: $0.efforts) }
        return "This room: " + own.compactMap { field in effective.setting[field].map { TeammateDefaults.valueLabel($0, field, catalog: catalog, agent: agent) } }.joined(separator: " · ")
    }

    /// Shown when a meter could not be read. Never a percentage.
    static func usageFallback(for agent: String) -> String {
        if agent == "grok" { return GrokPlanUsage.missingNote }
        if agent == "claude" { return ClaudePlanUsage.missingNote }
        if isOpenClaw(agent) { return "Usage is set in the gateway." }
        return "Usage: Not reported"
    }
}
